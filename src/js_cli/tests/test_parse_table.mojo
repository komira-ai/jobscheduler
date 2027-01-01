# =============================================================================
# test_parse_table.mojo: the command line and the help are made from the
# command table, whatever it holds: a table with a flag of every kind, a
# `oneof`, a retry key, a command of one word and a doc of one sentence.
# =============================================================================

from cli_flags import CliError, CliErrorKind
from std.testing import assert_equal, assert_false, assert_true

from js_cli import CommandLine, help_text_of, parse_command_line_of
from js_job_surface import Choice, Command, Flag, Idempotency, Kind


def _flag(name: String, var kind: Kind, repeated: Bool = False, required: Bool = False, oneof: String = "") -> Flag:
    var group = Optional[String]()
    if oneof.byte_length() > 0:
        group = Optional[String](oneof)
    return Flag(
        name=name,
        field=[name],
        kind=kind^,
        repeated=repeated,
        required=required,
        oneof=group^,
        doc=String("The ", name, "."),
    )


def _text() -> Kind:
    return Kind.scalar(Kind.TEXT)


def _table() -> List[Command]:
    var modes: List[Choice] = [Choice("off", "MODE_OFF"), Choice("on", "MODE_ON")]
    var flags = List[Flag]()
    flags.append(_flag("wait", Kind.seconds()))
    flags.append(_flag("mode", Kind.enumeration(modes^), repeated=True))
    flags.append(_flag("f64", Kind.scalar(Kind.F64)))
    flags.append(_flag("f32", Kind.scalar(Kind.F32)))
    flags.append(_flag("i32", Kind.scalar(Kind.I32)))
    flags.append(_flag("i64", Kind.scalar(Kind.I64)))
    flags.append(_flag("u32", Kind.scalar(Kind.U32)))
    flags.append(_flag("u64", Kind.scalar(Kind.U64)))
    flags.append(_flag("ok", Kind.scalar(Kind.BOOL)))
    flags.append(_flag("pairs", Kind.pair(Kind.U32, Kind.I32, List[Choice]()), repeated=True))
    flags.append(_flag("key", _text()))
    flags.append(_flag("names", _text(), repeated=True))
    flags.append(_flag("file", Kind.file()))
    flags.append(_flag("a", _text(), oneof="choice"))
    flags.append(_flag("b", _text(), oneof="choice"))
    flags.append(_flag("c", _text(), oneof="other"))
    flags.append(_flag("d", _text(), oneof="other"))
    flags.append(_flag("must", _text(), required=True))
    var table = List[Command]()
    table.append(
        Command(
            path=["thing", "set"],
            rpc="SetThing",
            doc="Sets a thing. Changes it for good.",
            idempotency=Idempotency.UNKNOWN,
            request="t.v1.SetThingRequest",
            response="t.v1.SetThingResponse",
            streaming=False,
            retry_key=Optional[List[String]](["key"]),
            flags=flags^,
        )
    )
    table.append(
        Command(
            path=["solo"],
            rpc="Solo",
            doc="Does one thing",
            idempotency=Idempotency.UNKNOWN,
            request="t.v1.SoloRequest",
            response="t.v1.SoloResponse",
            streaming=False,
            retry_key=None,
            flags=List[Flag](),
        )
    )
    return table^


def _parse(var args: List[String]) raises -> CommandLine:
    return parse_command_line_of(_table(), args)


def _refused(var args: List[String]) raises -> CliError:
    try:
        _ = parse_command_line_of(_table(), args)
    except e:
        return e^
    raise Error("the command line was accepted")


def _given(line: CommandLine) -> String:
    var out = String()
    for i in range(len(line.given)):
        if i > 0:
            out += " "
        out += line.given[i].name
        out += "="
        for j in range(len(line.given[i].values)):
            if j > 0:
                out += ","
            out += line.given[i].values[j]
    return out^


def test_a_signed_number_and_a_float_may_be_negative() raises:
    var line = _parse(
        ["thing", "set", "--must", "m", "--i32", "-3", "--i64", "-9", "--f64", "-1.5", "--f32", "-.5"]
    )
    assert_equal(_given(line), "f64=-1.5 f32=-.5 i32=-3 i64=-9 must=m")
    var infinite = _parse(["thing", "set", "--must", "m", "--f64", "-inf", "--f32", "-1e3"])
    assert_equal(_given(infinite), "f64=-inf f32=-1e3 must=m")


def test_a_number_that_is_not_signed_is_not_negative() raises:
    var flags: List[String] = ["u32", "u64", "wait", "ok", "mode"]
    for i in range(len(flags)):
        var flag = flags[i]
        var e = _refused(["thing", "set", "--must", "m", String("--", flag), "-3"])
        assert_true(e.kind == CliErrorKind.MISSING_VALUE)
    var word = _refused(["thing", "set", "--must", "m", "--i32", "-x"])
    assert_true(word.kind == CliErrorKind.MISSING_VALUE)
    var text = _parse(["thing", "set", "--must", "m", "--names", "-3", "--key", "-x"])
    assert_equal(_given(text), "key=-x names=-3 must=m")
    # A file path is not a text: a value that starts with a dash is not one.
    var file = _refused(["thing", "set", "--must", "m", "--file", "-3"])
    assert_true(file.kind == CliErrorKind.MISSING_VALUE)


def test_every_kind_of_value_is_held_to_its_kind() raises:
    var line = _parse(
        ["thing", "set", "--must", "m", "--wait", "2h", "--u32", "7", "--u64", "9", "--ok", "false", "--pairs", "1=-2", "--pairs", "3=4", "--mode", "on", "--mode", "off"]
    )
    assert_equal(_given(line), "wait=2h mode=on,off u32=7 u64=9 ok=false pairs=1=-2,3=4 must=m")
    assert_equal(
        _refused(["thing", "set", "--pairs", "x=1"]).text,
        "error: invalid value 'x=1' for '--pairs <KEY=VALUE>': \"x\" is not a whole number below 2^32\n\nFor more information, try '--help'.\n",
    )
    assert_equal(
        _refused(["thing", "set", "--pairs", "1=z"]).text,
        "error: invalid value '1=z' for '--pairs <KEY=VALUE>': \"z\" is not a 32-bit integer\n\nFor more information, try '--help'.\n",
    )
    assert_equal(
        _refused(["thing", "set", "--f32", "high"]).text,
        "error: invalid value 'high' for '--f32 <X>': \"high\" is not a number\n\nFor more information, try '--help'.\n",
    )
    assert_equal(
        _refused(["thing", "set", "--i64=9223372036854775808"]).text,
        "error: invalid value '9223372036854775808' for '--i64 <N>': \"9223372036854775808\" is not a 64-bit integer\n\nFor more information, try '--help'.\n",
    )
    assert_equal(
        _refused(["thing", "set", "--wait=0"]).text,
        "error: invalid value '0' for '--wait <DURATION>': \"0\" is not a positive duration such as 90, 90s, 15m or 2h\n\nFor more information, try '--help'.\n",
    )
    assert_equal(
        _refused(["thing", "set", "--mode", "dim"]).text,
        "error: invalid value 'dim' for '--mode <NAME>'\n  [possible values: off, on]\n\nFor more information, try '--help'.\n",
    )


def test_two_flags_of_one_oneof_cannot_be_given_together() raises:
    var e = _refused(["thing", "set", "--must", "m", "--a", "1", "--b", "2"])
    assert_true(e.kind == CliErrorKind.CONFLICT)
    assert_equal(
        e.text,
        "error: the argument '--b <TEXT>' cannot be used with '--a <TEXT>'\n\nUsage: js thing set [OPTIONS] --must <TEXT>\n\nFor more information, try '--help'.\n",
    )
    var other = _refused(["thing", "set", "--must", "m", "--d", "1", "--c", "2"])
    assert_true(other.kind == CliErrorKind.CONFLICT)
    assert_equal(e.exit_status, 2)


def test_flags_of_different_oneofs_and_one_flag_of_a_oneof_are_accepted() raises:
    var line = _parse(["thing", "set", "--must", "m", "--a", "1", "--c", "2"])
    assert_equal(_given(line), "a=1 c=2 must=m")
    var one = _parse(["thing", "set", "--must", "m", "--b", "x"])
    assert_equal(_given(one), "b=x must=m")


def test_request_conflicts_with_the_oneof_flags_and_the_rest_but_the_key() raises:
    var ok = _parse(["thing", "set", "--request", "r", "--key", "k"])
    assert_equal(ok.request.value(), "r")
    assert_equal(_given(ok), "key=k")
    var e = _refused(["thing", "set", "--request", "r", "--a", "1"])
    assert_true(e.kind == CliErrorKind.CONFLICT)


def test_a_required_flag_is_waived_by_request_only() raises:
    var e = _refused(["thing", "set"])
    assert_true(e.kind == CliErrorKind.MISSING_REQUIRED)
    assert_equal(
        e.text,
        "error: the following required arguments were not provided:\n  --must <TEXT>\n\nUsage: js thing set [OPTIONS] --must <TEXT>\n\nFor more information, try '--help'.\n",
    )
    var waived = _parse(["thing", "set", "--request=r.json"])
    assert_equal(len(waived.given), 0)


def test_a_one_word_command_is_its_own_group() raises:
    var line = _parse(["solo"])
    assert_equal(len(line.words), 1)
    assert_equal(line.words[0], "solo")
    assert_equal(len(_parse(["solo", "--request", "-"]).words), 1)


def test_the_summary_of_a_doc_is_its_first_sentence_or_all_of_it() raises:
    var root = help_text_of(_table(), List[String]())
    assert_true(root.find("  thing  The thing calls of the job service\n").or_else(-1) >= 0)
    assert_true(root.find("  solo   Does one thing\n").or_else(-1) >= 0)
    var group = help_text_of(_table(), ["thing"])
    assert_true(group.find("  set   Sets a thing.\n").or_else(-1) >= 0)
    var command = help_text_of(_table(), ["thing", "set"])
    assert_true(command.startswith("Sets a thing. Changes it for good.\n\nUsage: js thing set [OPTIONS] --must <TEXT>\n"))


def _flag_lines(text: String) -> List[String]:
    """The lines of a help text that name a flag."""
    var out = List[String]()
    var parts = text.split("\n")
    for i in range(len(parts)):
        if String(parts[i]).startswith("      --"):
            out.append(String(parts[i]))
    return out^


def test_flags_are_listed_after_the_globals_and_request_by_name() raises:
    var lines = _flag_lines(help_text_of(_table(), ["thing", "set"]))
    var names: List[String] = [
        "--server <URL>",
        "--token-file <PATH>",
        "--ca-cert <PATH>",
        "--json",
        "--request <PATH>",
        "--a <TEXT>",
        "--b <TEXT>",
        "--c <TEXT>",
        "--d <TEXT>",
        "--f32 <X>",
        "--f64 <X>",
        "--file <PATH>",
        "--i32 <N>",
        "--i64 <N>",
        "--key <TEXT>",
        "--mode <NAME>",
        "--must <TEXT>",
        "--names <TEXT>",
        "--ok <BOOL>",
        "--pairs <KEY=VALUE>",
        "--u32 <N>",
        "--u64 <N>",
        "--wait <DURATION>",
    ]
    assert_equal(len(lines), len(names))
    for i in range(len(names)):
        assert_equal(lines[i], String("      ", names[i]))


def test_how_a_flag_is_written_follows_its_kind_and_repeat() raises:
    var text = help_text_of(_table(), ["thing", "set"])
    assert_true(text.find("      --wait <DURATION>\n          The wait. A duration: 90, 90s, 15m or 2h.\n").or_else(-1) >= 0)
    assert_true(text.find("      --names <TEXT>\n          The names. Repeat for more.\n").or_else(-1) >= 0)
    assert_true(text.find("      --pairs <KEY=VALUE>\n          The pairs. KEY=VALUE; repeat for more.\n").or_else(-1) >= 0)
    assert_true(text.find("      --file <PATH>\n          The file. Read from a file holding the field's value in proto3 JSON.\n").or_else(-1) >= 0)
    assert_true(text.find("      --mode <NAME>\n          The mode. Repeat for more.\n          \n          [possible values: off, on]\n").or_else(-1) >= 0)
    assert_true(text.find("      --key <TEXT>\n          The key.\n\n").or_else(-1) >= 0)
    assert_true(text.find("      --request <PATH>\n          The whole request, one JSON object in proto3 JSON, read from this file, or from standard input when it is `-`. No other flag of the command may be given with it but --id, whose value replaces the request's id\n").or_else(-1) >= 0)


def main() raises:
    test_a_signed_number_and_a_float_may_be_negative()
    test_a_number_that_is_not_signed_is_not_negative()
    test_every_kind_of_value_is_held_to_its_kind()
    test_two_flags_of_one_oneof_cannot_be_given_together()
    test_flags_of_different_oneofs_and_one_flag_of_a_oneof_are_accepted()
    test_request_conflicts_with_the_oneof_flags_and_the_rest_but_the_key()
    test_a_required_flag_is_waived_by_request_only()
    test_a_one_word_command_is_its_own_group()
    test_the_summary_of_a_doc_is_its_first_sentence_or_all_of_it()
    test_flags_are_listed_after_the_globals_and_request_by_name()
    test_how_a_flag_is_written_follows_its_kind_and_repeat()
