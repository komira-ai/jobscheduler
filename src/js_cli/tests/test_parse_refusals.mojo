# =============================================================================
# test_parse_refusals.mojo: the command lines `js` refuses, each with clap's
# text and exit status 2, nothing on stdout (crates/js-cli/tests/cli/
# {flags,jobs,call,help,binary}.rs).
# =============================================================================

from cli_flags import CliError, CliErrorKind
from std.testing import assert_equal, assert_false, assert_true

from js_cli import parse_command_line

comptime _TRY = "\n\nFor more information, try '--help'.\n"


def _refused(var args: List[String]) raises -> CliError:
    try:
        _ = parse_command_line(args)
    except e:
        return e^
    raise Error("the command line was accepted")


def _check(args: List[String], kind: CliErrorKind, text: String) raises:
    var e = _refused(args.copy())
    assert_true(e.kind == kind)
    assert_equal(e.text, text)
    assert_equal(e.exit_status, 2)
    assert_false(e.to_stdout())


def test_an_unknown_subcommand_is_unrecognized() raises:
    _check(
        ["lease"],
        CliErrorKind.UNKNOWN_SUBCOMMAND,
        "error: unrecognized subcommand 'lease'\n\nUsage: js [OPTIONS] <COMMAND>" + _TRY,
    )
    _check(
        ["lease", "acquire", "--class", "c"],
        CliErrorKind.UNKNOWN_SUBCOMMAND,
        "error: unrecognized subcommand 'lease'\n\nUsage: js [OPTIONS] <COMMAND>" + _TRY,
    )
    _check(
        ["join-token", "mint"],
        CliErrorKind.UNKNOWN_SUBCOMMAND,
        "error: unrecognized subcommand 'join-token'\n\nUsage: js [OPTIONS] <COMMAND>" + _TRY,
    )
    _check(
        ["job", "lease"],
        CliErrorKind.UNKNOWN_SUBCOMMAND,
        "error: unrecognized subcommand 'lease'\n\nUsage: js job [OPTIONS] <COMMAND>" + _TRY,
    )


def test_an_unknown_flag_is_an_unexpected_argument() raises:
    _check(
        ["--no-such-flag", "job", "list"],
        CliErrorKind.UNKNOWN_ARGUMENT,
        "error: unexpected argument '--no-such-flag' found\n\nUsage: js [OPTIONS] <COMMAND>" + _TRY,
    )
    _check(
        ["job", "get", "--job-id", "j", "--bogus=1"],
        CliErrorKind.UNKNOWN_ARGUMENT,
        "error: unexpected argument '--bogus' found\n\nUsage: js job get [OPTIONS] --job-id <TEXT>" + _TRY,
    )
    _check(
        ["pool", "list", "-x"],
        CliErrorKind.UNKNOWN_ARGUMENT,
        "error: unexpected argument '-x' found\n\nUsage: js pool list [OPTIONS]" + _TRY,
    )


def test_a_word_after_a_command_is_an_unexpected_argument() raises:
    _check(
        ["pool", "list", "extra"],
        CliErrorKind.UNKNOWN_ARGUMENT,
        "error: unexpected argument 'extra' found\n\nUsage: js pool list [OPTIONS]" + _TRY,
    )


def test_the_flags_of_another_command_are_unknown() raises:
    _check(
        ["job", "list", "--job-id", "j"],
        CliErrorKind.UNKNOWN_ARGUMENT,
        "error: unexpected argument '--job-id' found\n\nUsage: js job list [OPTIONS]" + _TRY,
    )
    _check(
        ["job", "wait", "--job-id", "j", "--request", "r"],
        CliErrorKind.UNKNOWN_ARGUMENT,
        "error: unexpected argument '--request' found\n\nUsage: js job wait [OPTIONS] --job-id <TEXT>" + _TRY,
    )


def test_a_missing_required_flag_is_named_with_the_usage() raises:
    _check(
        ["job", "get"],
        CliErrorKind.MISSING_REQUIRED,
        "error: the following required arguments were not provided:\n  --job-id <TEXT>\n\nUsage: js job get [OPTIONS] --job-id <TEXT>" + _TRY,
    )
    _check(
        ["--server", "s", "host", "cordon", "--cordon-secs", "90"],
        CliErrorKind.MISSING_REQUIRED,
        "error: the following required arguments were not provided:\n  --host-id <TEXT>\n\nUsage: js host cordon [OPTIONS] --host-id <TEXT>" + _TRY,
    )
    _check(
        ["job", "wait"],
        CliErrorKind.MISSING_REQUIRED,
        "error: the following required arguments were not provided:\n  --job-id <TEXT>\n\nUsage: js job wait [OPTIONS] --job-id <TEXT>" + _TRY,
    )
    _check(
        ["job", "follow", "--stream", "stdout"],
        CliErrorKind.MISSING_REQUIRED,
        "error: the following required arguments were not provided:\n  --job-id <TEXT>\n\nUsage: js job follow [OPTIONS] --job-id <TEXT>" + _TRY,
    )


def test_a_flag_given_twice_is_refused() raises:
    _check(
        ["job", "get", "--job-id", "a", "--job-id", "b"],
        CliErrorKind.GIVEN_TWICE,
        "error: the argument '--job-id <TEXT>' cannot be used multiple times\n\nUsage: js job get [OPTIONS] --job-id <TEXT>" + _TRY,
    )
    _check(
        ["pool", "list", "--server", "a", "--server=b"],
        CliErrorKind.GIVEN_TWICE,
        "error: the argument '--server <URL>' cannot be used multiple times\n\nUsage: js pool list [OPTIONS]" + _TRY,
    )


def test_a_flag_without_its_value_is_refused() raises:
    _check(
        ["pool", "list", "--server"],
        CliErrorKind.MISSING_VALUE,
        "error: a value is required for '--server <URL>' but none was supplied" + _TRY,
    )
    _check(
        ["pool", "list", "--server", "--json"],
        CliErrorKind.MISSING_VALUE,
        "error: a value is required for '--server <URL>' but none was supplied" + _TRY,
    )
    _check(
        ["job", "wait", "--job-id", "-x"],
        CliErrorKind.MISSING_VALUE,
        "error: a value is required for '--job-id <TEXT>' but none was supplied" + _TRY,
    )


def test_an_unsigned_number_is_not_negative() raises:
    _check(
        ["job", "list", "--page-size", "-3"],
        CliErrorKind.MISSING_VALUE,
        "error: a value is required for '--page-size <N>' but none was supplied" + _TRY,
    )
    _check(
        ["job", "list", "--page-size=-3"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value '-3' for '--page-size <N>': \"-3\" is not a whole number below 2^32" + _TRY,
    )


def test_a_switch_takes_no_value() raises:
    _check(
        ["pool", "list", "--json=yes"],
        CliErrorKind.UNEXPECTED_VALUE,
        "error: unexpected value 'yes' for '--json' found; no more were expected\n\nUsage: js pool list [OPTIONS]" + _TRY,
    )


def test_an_enum_value_that_is_not_a_short_name_lists_the_values() raises:
    _check(
        ["job", "list", "--states", "sleeping"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value 'sleeping' for '--states <NAME>'\n  [possible values: unspecified, queued, placed, starting, running, succeeded, failed, cancelled, lost, failed-to-start]"
        + _TRY,
    )
    _check(
        ["job", "follow", "--job-id", "j", "--stream", "both"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value 'both' for '--stream <NAME>'\n  [possible values: stdout, stderr]" + _TRY,
    )
    _check(
        ["job", "logs", "--job-id", "j", "--stream", "STDOUT"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value 'STDOUT' for '--stream <NAME>'\n  [possible values: unspecified, stdout, stderr]" + _TRY,
    )


def test_a_value_of_the_wrong_kind_is_refused_with_its_reason() raises:
    _check(
        ["job", "list", "--page-size", "many"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value 'many' for '--page-size <N>': \"many\" is not a whole number below 2^32" + _TRY,
    )
    _check(
        ["job", "list", "--queued-after-ms", "1e3"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value '1e3' for '--queued-after-ms <N>': \"1e3\" is not a whole number below 2^64" + _TRY,
    )
    _check(
        ["job", "submit", "--spec.needs.whole-host", "yes"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value 'yes' for '--spec.needs.whole-host <BOOL>': \"yes\" is not true or false" + _TRY,
    )
    _check(
        ["job", "submit", "--spec.priority", "3000000000"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value '3000000000' for '--spec.priority <N>': \"3000000000\" is not a 32-bit integer" + _TRY,
    )
    _check(
        ["job", "submit", "--spec.env", "NOEQ"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value 'NOEQ' for '--spec.env <KEY=VALUE>': \"NOEQ\" is not KEY=VALUE" + _TRY,
    )


def test_a_bad_duration_is_refused_with_the_rust_words() raises:
    var _values1: List[String] = ["soon", "0", "5x"]
    for _at1 in range(len(_values1)):
        var value = _values1[_at1]
        _check(
            ["host", "cordon", "--host-id", "h-1", "--cordon-secs", value],
            CliErrorKind.INVALID_VALUE,
            String("error: invalid value '", value, "' for '--cordon-secs <DURATION>': \"", value, "\" is not a positive duration such as 90, 90s, 15m or 2h", _TRY),
        )


def test_the_first_bad_value_of_the_line_is_the_one_named() raises:
    _check(
        ["job", "list", "--labels", "a=b", "--page-size", "x", "--queued-after-ms", "y"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value 'x' for '--page-size <N>': \"x\" is not a whole number below 2^32" + _TRY,
    )
    # Of a flag given more than once, the value that is bad, not the first.
    _check(
        ["job", "submit", "--spec.env", "A=b", "--spec.env", "C"],
        CliErrorKind.INVALID_VALUE,
        "error: invalid value 'C' for '--spec.env <KEY=VALUE>': \"C\" is not KEY=VALUE" + _TRY,
    )


def test_a_bad_value_is_refused_even_when_the_request_stands_in() raises:
    # `--request` conflicts with the flag, but the value is read first.
    var e = _refused(["job", "list", "--page-size", "many", "--request", "r"])
    assert_true(e.kind == CliErrorKind.INVALID_VALUE)


def test_request_cannot_be_given_with_a_flag_of_the_command() raises:
    var e = _refused(["job", "get", "--request", "r.json", "--job-id", "j"])
    assert_true(e.kind == CliErrorKind.CONFLICT)
    assert_equal(
        e.text,
        "error: the argument '--job-id <TEXT>' cannot be used with '--request <PATH>'\n\nUsage: js job get [OPTIONS]" + _TRY,
    )
    assert_equal(e.exit_status, 2)
    var first = _refused(["job", "get", "--job-id", "j", "--request", "r.json"])
    assert_true(first.kind == CliErrorKind.CONFLICT)
    assert_equal(
        first.text,
        "error: the argument '--request <PATH>' cannot be used with '--job-id <TEXT>'\n\nUsage: js job get [OPTIONS]" + _TRY,
    )


def test_request_cannot_be_given_with_a_flag_but_the_retry_key() raises:
    var e = _refused(["job", "submit", "--request", "r.json", "--spec.image", "i"])
    assert_true(e.kind == CliErrorKind.CONFLICT)
    assert_true(e.text.startswith("error: the argument '--spec.image <TEXT>' cannot be used with '--request <PATH>'\n"))
    var run = _refused(["job", "run", "--id", "j", "--request", "r", "--spec.args", "a"])
    assert_true(run.kind == CliErrorKind.CONFLICT)
    assert_true(run.text.startswith("error: the argument '--spec.args <TEXT>' cannot be used with '--request <PATH>'\n"))
    var list = _refused(["job", "list", "--states", "queued", "--request", "r"])
    assert_true(list.kind == CliErrorKind.CONFLICT)


def test_call_needs_its_method_and_its_request() raises:
    var both = "error: the following required arguments were not provided:\n  --request <PATH>\n  <METHOD>\n\nUsage: js call [OPTIONS] --request <PATH> <METHOD>" + _TRY
    _check(["call"], CliErrorKind.MISSING_REQUIRED, both)
    _check(["call", "--json"], CliErrorKind.MISSING_REQUIRED, both)
    _check(
        ["call", "--request", "-"],
        CliErrorKind.MISSING_REQUIRED,
        "error: the following required arguments were not provided:\n  <METHOD>\n\nUsage: js call [OPTIONS] --request <PATH> <METHOD>" + _TRY,
    )
    _check(
        ["call", "jobscheduler.v1.JobService/GetJob"],
        CliErrorKind.MISSING_REQUIRED,
        "error: the following required arguments were not provided:\n  --request <PATH>\n\nUsage: js call [OPTIONS] --request <PATH> <METHOD>" + _TRY,
    )


def test_call_takes_one_method() raises:
    _check(
        ["call", "a/B", "c/D", "--request", "-"],
        CliErrorKind.UNKNOWN_ARGUMENT,
        "error: unexpected argument 'c/D' found\n\nUsage: js call [OPTIONS] --request <PATH> <METHOD>" + _TRY,
    )
    _check(
        ["call", "a/B", "--request", "-", "--request", "x"],
        CliErrorKind.GIVEN_TWICE,
        "error: the argument '--request <PATH>' cannot be used multiple times\n\nUsage: js call [OPTIONS] --request <PATH> <METHOD>" + _TRY,
    )


def test_a_command_without_a_subcommand_prints_its_help_on_stderr_and_exits_2() raises:
    # Nothing after `js`, or after a group: clap shows the help as an error.
    var bare = _refused(List[String]())
    assert_true(bare.kind == CliErrorKind.HELP)
    assert_equal(bare.exit_status, 2)
    assert_false(bare.to_stdout())
    assert_true(bare.text.startswith("Makes the calls of the job service\n\nUsage: js [OPTIONS] <COMMAND>\n"))
    var group = _refused(["job"])
    assert_true(group.kind == CliErrorKind.HELP)
    assert_equal(group.exit_status, 2)
    assert_true(group.text.startswith("The job calls of the job service\n\nUsage: js job [OPTIONS] <COMMAND>\n"))
    var deeper = _refused(["--json", "host"])
    assert_true(deeper.kind == CliErrorKind.HELP)
    assert_true(deeper.text.startswith("The host calls of the job service\n"))


def test_a_flag_without_a_subcommand_is_a_missing_subcommand() raises:
    _check(
        ["--json"],
        CliErrorKind.MISSING_SUBCOMMAND,
        "error: 'js' requires a subcommand but one was not provided\n  [subcommands: job, host, pool, provider, usage, call, help]\n\nUsage: js [OPTIONS] <COMMAND>" + _TRY,
    )
    _check(
        ["pool", "--server", "s"],
        CliErrorKind.MISSING_SUBCOMMAND,
        "error: 'js pool' requires a subcommand but one was not provided\n  [subcommands: list, help]\n\nUsage: js pool [OPTIONS] <COMMAND>" + _TRY,
    )


def test_version_is_only_the_programs() raises:
    _check(
        ["job", "--version"],
        CliErrorKind.UNKNOWN_ARGUMENT,
        "error: unexpected argument '--version' found\n\nUsage: js job [OPTIONS] <COMMAND>" + _TRY,
    )
    _check(
        ["job", "-V"],
        CliErrorKind.UNKNOWN_ARGUMENT,
        "error: unexpected argument '-V' found\n\nUsage: js job [OPTIONS] <COMMAND>" + _TRY,
    )


def main() raises:
    test_an_unknown_subcommand_is_unrecognized()
    test_an_unknown_flag_is_an_unexpected_argument()
    test_a_word_after_a_command_is_an_unexpected_argument()
    test_the_flags_of_another_command_are_unknown()
    test_a_missing_required_flag_is_named_with_the_usage()
    test_a_flag_given_twice_is_refused()
    test_a_flag_without_its_value_is_refused()
    test_an_unsigned_number_is_not_negative()
    test_a_switch_takes_no_value()
    test_an_enum_value_that_is_not_a_short_name_lists_the_values()
    test_a_value_of_the_wrong_kind_is_refused_with_its_reason()
    test_a_bad_duration_is_refused_with_the_rust_words()
    test_the_first_bad_value_of_the_line_is_the_one_named()
    test_a_bad_value_is_refused_even_when_the_request_stands_in()
    test_request_cannot_be_given_with_a_flag_of_the_command()
    test_request_cannot_be_given_with_a_flag_but_the_retry_key()
    test_call_needs_its_method_and_its_request()
    test_call_takes_one_method()
    test_a_command_without_a_subcommand_prints_its_help_on_stderr_and_exits_2()
    test_a_flag_without_a_subcommand_is_a_missing_subcommand()
    test_version_is_only_the_programs()
