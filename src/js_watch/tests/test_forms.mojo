# =============================================================================
# test_forms.mojo: the forms of a configuration file, a status page, a value and
# an output that the other tests leave out: the line a refusal names when a
# value spans lines, the fixed words for a file TOML refuses, a table written
# inline, the equality of the values the watcher compares, and a closed output.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_watch import Config, ConfigError, Failure, Machine, MemoryOutput, PoolBeat, Status, parse_status
from js_watch.output import put

comptime _HEAD: String = 'scheduler_id = "s"\ncloud = "lambda"\n'
comptime _KNOWN: String = (
    "`scheduler_id`, `cloud`, `status_url`, `interval_secs`, `stale_after_secs`,"
    " `confirm_ticks`, `sweep_every_secs`, `repeat_after_secs`, `lambda`, `alerts`"
)


def _dir(name: String) raises -> String:
    var path = test_tmpdir() + "/watch_forms_" + name
    _ = mkdirat(at_cwd(), path, 0o700)
    return path^


def _bytes(dir: String, name: String, data: List[UInt8]) raises -> String:
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(Span(data))
    fchmod(file.raw(), 0o600)
    file.close()
    return path^


def _text(dir: String, name: String, text: String) raises -> String:
    return _bytes(dir, name, List[UInt8](text.as_bytes()))


def _said(path: String) raises -> String:
    try:
        _ = Config.load(path)
    except e:
        return String(e)
    raise Error(String(path, ": the file was accepted"))


def _after_path(said: String, path: String) raises -> String:
    """What `said` says after the path of the file and its colon."""
    assert_true(said.startswith(path + ": "), said)
    return String(said[byte = path.byte_length() + 2 : said.byte_length()])


def test_a_refusal_counts_the_lines_of_values_that_span_lines() raises:
    var dir = _dir("spans")
    var text = String(
        _HEAD,
        'status_url = """\n',
        'http://127.0.0.1:1 # \\" ] [ "quoted" \\\\\n',
        '"""\n',
        "interval_secs = 5 # a ] comment [\n",
        "bogus = [\n",
        '  "x]\\"y", \'z[\', # ]\n',
        "  '''\n",
        "lit ] [\n",
        "''',\n",
        "  { k = 1 },\n",
        "]\n",
    )
    var path = _text(dir, "spans.toml", text)
    assert_equal(_after_path(_said(path), path), String("line 7: unknown field `bogus`, expected one of ", _KNOWN))


def test_a_refusal_names_the_line_of_a_quoted_key_and_of_a_key_after_a_value_that_spans_lines() raises:
    var dir = _dir("quoted")
    var path = _text(dir, "quoted.toml", String(_HEAD, '"odd key" = 1\n'))
    assert_equal(_after_path(_said(path), path), String("line 3: unknown field `odd key`, expected one of ", _KNOWN))
    var literal = _text(dir, "literal.toml", String(_HEAD, "'odd' = 1\n"))
    assert_equal(_after_path(_said(literal), literal), String("line 3: unknown field `odd`, expected one of ", _KNOWN))
    var after = _text(dir, "after.toml", String(_HEAD, "# a comment\n\n[lambda]\napi_key_file = 'k'\nbogus = 1\n"))
    assert_equal(
        _after_path(_said(after), after),
        "line 7: unknown field `bogus`, expected `api_key_file` or `api_url`",
    )


def test_a_table_written_inline_is_named_by_the_line_of_its_key() raises:
    var dir = _dir("inline")
    var lacking = _text(dir, "lacking.toml", String(_HEAD, "lambda = { api_url = 'http://127.0.0.1:2' }\n"))
    assert_equal(_after_path(_said(lacking), lacking), "line 3: missing field `api_key_file`")
    var extra = _text(dir, "extra.toml", String(_HEAD, "lambda = { api_key_file = 'k', bogus = 1 }\n"))
    assert_equal(
        _after_path(_said(extra), extra),
        "line 3: unknown field `bogus`, expected `api_key_file` or `api_url`",
    )


def test_a_table_or_a_path_of_the_wrong_type_is_refused_by_key_and_type() raises:
    var dir = _dir("types")
    var lambda_value = _text(dir, "lambda.toml", String(_HEAD, "lambda = 5\n"))
    assert_equal(_after_path(_said(lambda_value), lambda_value), 'line 3: "lambda" has a wrong type or form, expected struct LambdaTable')
    var alerts_value = _text(dir, "alerts.toml", String(_HEAD, "alerts = 5\n"))
    assert_equal(_after_path(_said(alerts_value), alerts_value), 'line 3: "alerts" has a wrong type or form, expected struct AlertsTable')
    var path_value = _text(dir, "path.toml", String(_HEAD, "[lambda]\napi_key_file = 5\n"))
    assert_equal(_after_path(_said(path_value), path_value), 'line 4: "api_key_file" has a wrong type or form, expected path string')


def test_a_directory_is_not_a_configuration_file() raises:
    var dir = _dir("directory")
    var said = _said(dir)
    assert_true(said.startswith(dir + ": cannot be read: "), said)


def test_a_file_toml_refuses_is_refused_in_fixed_words_without_its_text() raises:
    var dir = _dir("refused")
    var deep = String("a = ")
    for _ in range(200):
        deep += "["
    for _ in range(200):
        deep += "]"
    var texts: List[String] = [
        'a = "x\x01y"\n',
        'a = "abc\n',
        'a = "\\q"\n',
        "a = 0123\n",
        "a = 99999999999999999999\n",
        "a = 2024-02-30\n",
        deep + "\n",
    ]
    var words: List[String] = [
        "a control character where TOML allows none",
        "a string is not closed",
        "an escape in a string is not one TOML defines",
        "a number is not written as TOML writes one",
        "an integer is outside 64 bits",
        "a date or time is not valid",
        "tables or arrays are nested too deep",
    ]
    for i in range(len(texts)):
        var path = _text(dir, String("refused_", i, ".toml"), texts[i])
        var said = _after_path(_said(path), path)
        assert_true(said.startswith("line 1: "), said)
        assert_true(said.endswith(words[i]), said)
        assert_false("SECRET" in said)
    var raw = List[UInt8]()
    raw.append(255)
    raw.append(254)
    var path = _bytes(dir, "not_utf8.toml", raw)
    assert_equal(_after_path(_said(path), path), "line 1: the file is not UTF-8")


def test_two_beats_are_equal_when_their_tick_time_and_scaler_flag_are() raises:
    var a = PoolBeat(Optional[UInt64](5), True)
    assert_true(a == PoolBeat(Optional[UInt64](5), True))
    assert_false(a != PoolBeat(Optional[UInt64](5), True))
    assert_true(a != PoolBeat(Optional[UInt64](6), True))
    assert_true(a != PoolBeat(None, True))
    assert_true(a != PoolBeat(Optional[UInt64](5), False))
    assert_true(PoolBeat(None, False) == PoolBeat(None, False))


def test_two_machines_are_equal_when_their_host_and_cloud_id_are() raises:
    var a = Machine(String("js-a"), Optional[String]("i-1"))
    assert_true(a == Machine(String("js-a"), Optional[String]("i-1")))
    assert_false(a != Machine(String("js-a"), Optional[String]("i-1")))
    assert_true(a != Machine(String("js-b"), Optional[String]("i-1")))
    assert_true(a != Machine(String("js-a"), Optional[String]("i-2")))
    assert_true(a != Machine(String("js-a"), None))
    assert_true(Machine(String("js-a"), None) == Machine(String("js-a"), None))


def test_two_statuses_are_equal_when_pools_beats_and_machines_are() raises:
    var a = Status()
    a.set_beat("gpu", PoolBeat(Optional[UInt64](5), True))
    a.add_machine("js-a", Optional[String]("i-1"))
    var same = Status()
    same.set_beat("gpu", PoolBeat(Optional[UInt64](5), True))
    same.add_machine("js-a", Optional[String]("i-1"))
    assert_true(a == same)
    assert_false(a != same)

    var other_beat = Status()
    other_beat.set_beat("gpu", PoolBeat(Optional[UInt64](6), True))
    other_beat.add_machine("js-a", Optional[String]("i-1"))
    assert_true(a != other_beat)

    var other_machine = Status()
    other_machine.set_beat("gpu", PoolBeat(Optional[UInt64](5), True))
    other_machine.add_machine("js-b", Optional[String]("i-1"))
    assert_true(a != other_machine)

    var other_pool = Status()
    other_pool.set_beat("cpu", PoolBeat(Optional[UInt64](5), True))
    other_pool.add_machine("js-a", Optional[String]("i-1"))
    assert_true(a != other_pool)

    var more = same.copy()
    more.add_machine("js-c", None)
    assert_true(a != more)


def test_a_page_whose_machines_are_not_a_list_is_not_the_pools_json() raises:
    var said = String()
    try:
        _ = parse_status('{"pools":[{"name":"gpu","machines":5}]}')
    except e:
        said = String(e)
    assert_equal(said, "the status page is not the pools JSON")


def test_a_closed_output_refuses_a_write_with_its_reason_and_failures_compare_by_code_and_message() raises:
    var out = MemoryOutput.closed("pipe closed")
    var said = String()
    try:
        put(out, "text")
    except e:
        said = String(e)
    assert_equal(said, "pipe closed")
    assert_true(Failure(1, "x") == Failure(1, "x"))
    assert_true(Failure(1, "x") != Failure(2, "x"))
    assert_true(Failure(1, "x") != Failure(1, "y"))


def main() raises:
    test_a_refusal_counts_the_lines_of_values_that_span_lines()
    test_a_refusal_names_the_line_of_a_quoted_key_and_of_a_key_after_a_value_that_spans_lines()
    test_a_table_written_inline_is_named_by_the_line_of_its_key()
    test_a_table_or_a_path_of_the_wrong_type_is_refused_by_key_and_type()
    test_a_directory_is_not_a_configuration_file()
    test_a_file_toml_refuses_is_refused_in_fixed_words_without_its_text()
    test_two_beats_are_equal_when_their_tick_time_and_scaler_flag_are()
    test_two_machines_are_equal_when_their_host_and_cloud_id_are()
    test_two_statuses_are_equal_when_pools_beats_and_machines_are()
    test_a_page_whose_machines_are_not_a_list_is_not_the_pools_json()
    test_a_closed_output_refuses_a_write_with_its_reason_and_failures_compare_by_code_and_message()
    print("test_forms: PASS")
