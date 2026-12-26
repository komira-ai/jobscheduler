# =============================================================================
# test_merge.mojo: how the values of the flags of a command are put together
# into the JSON of its request: `placed` (a value at its field path), `merge`
# (deeply, as joining encoded messages does), and `given_value` (the value of
# one flag from every time it was given: last wins, a repeated flag is an
# array, `KEY=VALUE` flags are one object, a file flag is read), with its
# refusals.
# =============================================================================

from std.testing import assert_equal
from json import JsonValue, parse_json_value

from js_cli import FileSource, given_value, merge, placed
from js_job_surface import Choice, Flag, Kind


struct MemoryFiles(FileSource):
    """Files held in memory: a path with its text; any other path is missing."""

    var paths: List[String]
    var texts: List[String]

    def __init__(out self):
        self.paths = List[String]()
        self.texts = List[String]()

    def add(mut self, path: String, text: String):
        self.paths.append(path)
        self.texts.append(text)

    def read_text(self, path: String) raises -> String:
        for k in range(len(self.paths)):
            if self.paths[k] == path:
                return self.texts[k].copy()
        raise Error("No such file or directory (os error 2)")


def _flag(name: String, kind: Kind, repeated: Bool) -> Flag:
    return Flag(name.copy(), [name.copy()], kind.copy(), repeated, False, Optional[String](), "")


def _given(flag: Flag, values: List[String], mut files: MemoryFiles) -> String:
    """The JSON given for `flag`, `none` when nothing was, or `failure:` and
    the failure's exit status and message."""
    try:
        var got = given_value(flag, values, files)
        if not got:
            return "none"
        return got.value().serialize()
    except f:
        return "failure:" + String(f.exit_status()) + ":" + f.message()


def _words(a: String, b: String = "", c: String = "") -> List[String]:
    var out = List[String]()
    out.append(a)
    if b != "":
        out.append(b)
    if c != "":
        out.append(c)
    return out^


def test_a_value_is_placed_in_one_member_objects_along_its_path() raises:
    assert_equal(placed(["spec", "needs", "cpu_millis"], JsonValue.from_u64(UInt64(500))).serialize(), '{"spec":{"needs":{"cpu_millis":500}}}')
    assert_equal(placed(["id"], JsonValue.from_string("x")).serialize(), '{"id":"x"}')


def test_a_value_with_no_path_is_itself() raises:
    assert_equal(placed(List[String](), JsonValue.from_bool(True)).serialize(), "true")


def test_objects_merge_deeply_member_by_member() raises:
    var into = parse_json_value('{"spec":{"image":"img","needs":{"cpu":1}},"a":1}')
    merge(into, parse_json_value('{"spec":{"needs":{"memory":2},"args":["x"]},"b":2}'))
    assert_equal(
        into.serialize(),
        '{"spec":{"image":"img","needs":{"cpu":1,"memory":2},"args":["x"]},"a":1,"b":2}',
    )


def test_shared_prefixes_of_spec_needs_flags_merge_into_one_object() raises:
    var into = placed(["spec", "needs", "cpu_millis"], JsonValue.from_u64(UInt64(500)))
    merge(into, placed(["spec", "needs", "memory_mib"], JsonValue.from_u64(UInt64(64))))
    merge(into, placed(["spec", "image"], JsonValue.from_string("img")))
    assert_equal(into.serialize(), '{"spec":{"needs":{"cpu_millis":500,"memory_mib":64},"image":"img"}}')


def test_a_member_given_again_takes_the_later_value() raises:
    var into = parse_json_value('{"a":1,"b":{"c":1}}')
    merge(into, parse_json_value('{"a":2,"b":{"c":3}}'))
    assert_equal(into.serialize(), '{"a":2,"b":{"c":3}}')


def test_a_value_that_is_not_an_object_replaces_what_was_there() raises:
    var into = parse_json_value('{"a":{"x":1}}')
    merge(into, parse_json_value('{"a":[1]}'))
    assert_equal(into.serialize(), '{"a":[1]}')
    var scalar = JsonValue.from_u64(UInt64(1))
    merge(scalar, parse_json_value('{"a":1}'))
    assert_equal(scalar.serialize(), '{"a":1}')
    var object = parse_json_value('{"a":1}')
    merge(object, JsonValue.from_string("s"))
    assert_equal(object.serialize(), '"s"')


def test_a_flag_not_given_has_no_value() raises:
    var files = MemoryFiles()
    assert_equal(_given(_flag("name", Kind.scalar(Kind.TEXT), False), List[String](), files), "none")
    assert_equal(_given(_flag("name", Kind.file(), False), List[String](), files), "none")
    assert_equal(_given(_flag("name", Kind.scalar(Kind.TEXT), True), List[String](), files), "none")


def test_of_a_flag_that_is_not_repeated_the_last_value_wins() raises:
    var files = MemoryFiles()
    var flag = _flag("name", Kind.scalar(Kind.TEXT), False)
    assert_equal(_given(flag, _words("a"), files), '"a"')
    assert_equal(_given(flag, _words("a", "b", "c"), files), '"c"')
    var count = _flag("n", Kind.scalar(Kind.U32), False)
    assert_equal(_given(count, _words("1", "2"), files), "2")


def test_a_repeated_flag_is_an_array_in_the_order_given() raises:
    var files = MemoryFiles()
    var flag = _flag("spec.args", Kind.scalar(Kind.TEXT), True)
    assert_equal(_given(flag, _words("a", "--fast", "c"), files), '["a","--fast","c"]')
    assert_equal(_given(flag, _words("a"), files), '["a"]')


def test_the_pairs_of_a_flag_are_merged_into_one_object() raises:
    var files = MemoryFiles()
    var flag = _flag("labels", Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]()), True)
    assert_equal(_given(flag, _words("a=1", "b=2"), files), '{"a":"1","b":"2"}')
    assert_equal(_given(flag, _words("a=1", "b=2", "a=3"), files), '{"a":"3","b":"2"}')
    assert_equal(_given(flag, _words("a=1"), files), '{"a":"1"}')


def test_a_pair_flag_that_is_not_repeated_is_still_an_object() raises:
    var files = MemoryFiles()
    var flag = _flag("label", Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]()), False)
    assert_equal(_given(flag, _words("a=1"), files), '{"a":"1"}')


def test_a_repeated_flag_of_enum_values_is_an_array_of_their_names() raises:
    var files = MemoryFiles()
    var choices: List[Choice] = [Choice("a-b", "X_A_B"), Choice("c", "X_C")]
    var flag = _flag("modes", Kind.enumeration(choices^), True)
    assert_equal(_given(flag, _words("c", "a-b"), files), '["X_C","X_A_B"]')


def test_a_file_flag_holds_the_json_in_the_first_file_it_names() raises:
    var files = MemoryFiles()
    files.add("ports.json", '{"hostPort": 80}')
    files.add("other.json", "[1]")
    var flag = _flag("spec.ports-file", Kind.file(), False)
    assert_equal(_given(flag, _words("ports.json"), files), '{"hostPort":80}')
    assert_equal(_given(flag, _words("ports.json", "other.json"), files), '{"hostPort":80}')


def test_a_file_flag_that_cannot_be_read_is_a_usage_failure_naming_it() raises:
    var files = MemoryFiles()
    var flag = _flag("spec.ports-file", Kind.file(), False)
    assert_equal(
        _given(flag, _words("missing.json"), files),
        "failure:2:--spec.ports-file: missing.json: No such file or directory (os error 2)",
    )


def test_a_file_flag_whose_file_is_not_json_is_a_usage_failure_with_serdes_words() raises:
    var files = MemoryFiles()
    files.add("junk.json", "{")
    files.add("empty.json", "")
    var flag = _flag("spec.ports-file", Kind.file(), False)
    assert_equal(
        _given(flag, _words("junk.json"), files),
        "failure:2:--spec.ports-file: junk.json: is not JSON: EOF while parsing an object at line 1 column 1",
    )
    assert_equal(
        _given(flag, _words("empty.json"), files),
        "failure:2:--spec.ports-file: empty.json: is not JSON: EOF while parsing a value at line 1 column 0",
    )


def test_a_value_the_kind_refuses_is_a_usage_failure_naming_the_flag() raises:
    var files = MemoryFiles()
    var flag = _flag("cordon-secs", Kind.seconds(), False)
    assert_equal(
        _given(flag, _words("5d"), files),
        'failure:2:--cordon-secs: "5d" is not a positive duration such as 90, 90s, 15m or 2h',
    )
    assert_equal(
        _given(_flag("n", Kind.scalar(Kind.U32), True), _words("1", "x"), files),
        'failure:2:--n: "x" is not a whole number below 2^32',
    )


def main() raises:
    test_a_value_is_placed_in_one_member_objects_along_its_path()
    test_a_value_with_no_path_is_itself()
    test_objects_merge_deeply_member_by_member()
    test_shared_prefixes_of_spec_needs_flags_merge_into_one_object()
    test_a_member_given_again_takes_the_later_value()
    test_a_value_that_is_not_an_object_replaces_what_was_there()
    test_a_flag_not_given_has_no_value()
    test_of_a_flag_that_is_not_repeated_the_last_value_wins()
    test_a_repeated_flag_is_an_array_in_the_order_given()
    test_the_pairs_of_a_flag_are_merged_into_one_object()
    test_a_pair_flag_that_is_not_repeated_is_still_an_object()
    test_a_repeated_flag_of_enum_values_is_an_array_of_their_names()
    test_a_file_flag_holds_the_json_in_the_first_file_it_names()
    test_a_file_flag_that_cannot_be_read_is_a_usage_failure_naming_it()
    test_a_file_flag_whose_file_is_not_json_is_a_usage_failure_with_serdes_words()
    test_a_value_the_kind_refuses_is_a_usage_failure_naming_the_flag()
