# =============================================================================
# test_parse_help.mojo: `--help`, `-h`, `help`, `--version` and a bare `js`:
# which text each raises, where it is printed and with which exit status
# (crates/js-cli/tests/cli/{flags,help}.rs).
# =============================================================================

from cli_flags import CliError, CliErrorKind
from std.testing import assert_equal, assert_false, assert_true

from js_cli import VERSION, help_text, parse_command_line


def _raised(var args: List[String]) raises -> CliError:
    try:
        _ = parse_command_line(args)
    except e:
        return e^
    raise Error("the command line was accepted")


def _help(args: List[String], words: List[String]) raises:
    var e = _raised(args.copy())
    assert_true(e.kind == CliErrorKind.HELP)
    assert_equal(e.exit_status, 0)
    assert_true(e.to_stdout())
    assert_equal(e.text, help_text(words))


def test_the_version_is_the_workspace_version() raises:
    assert_equal(VERSION, "0.1.0")
    var e = _raised(["--version"])
    assert_true(e.kind == CliErrorKind.VERSION)
    assert_equal(e.text, "js 0.1.0\n")
    assert_equal(e.exit_status, 0)
    assert_true(e.to_stdout())
    assert_equal(_raised(["-V"]).text, "js 0.1.0\n")
    assert_equal(_raised(["--json", "--version"]).text, "js 0.1.0\n")


def test_help_of_the_program_is_its_help_text() raises:
    _help(["--help"], List[String]())
    _help(["-h"], List[String]())
    _help(["--json", "--help"], List[String]())
    _help(["--server", "s", "-h", "job"], List[String]())


def test_help_of_a_group_and_of_a_command_is_its_help_text() raises:
    _help(["job", "--help"], ["job"])
    _help(["host", "-h"], ["host"])
    _help(["job", "get", "--help"], ["job", "get"])
    _help(["--json", "job", "--server", "s", "follow", "--help"], ["job", "follow"])
    _help(["usage", "--help"], ["usage"])
    _help(["call", "--help"], ["call"])
    _help(["call", "jobscheduler.v1.JobService/GetJob", "-h"], ["call"])


def test_help_is_read_before_the_required_flags_are_checked() raises:
    _help(["job", "get", "--help"], ["job", "get"])
    _help(["host", "cordon", "-h", "--cordon-secs", "90"], ["host", "cordon"])


def test_the_help_word_names_the_command_it_is_asked_about() raises:
    _help(["help"], List[String]())
    _help(["help", "job"], ["job"])
    _help(["help", "job", "get"], ["job", "get"])
    _help(["help", "host", "host-taint"], ["host", "host-taint"])
    _help(["help", "usage"], ["usage"])
    _help(["help", "call"], ["call"])
    _help(["job", "help"], ["job"])
    _help(["job", "help", "run"], ["job", "run"])
    _help(["--server", "s", "help", "pool", "list"], ["pool", "list"])


def test_help_of_a_word_that_names_nothing_is_an_unrecognized_subcommand() raises:
    var e = _raised(["help", "lease"])
    assert_true(e.kind == CliErrorKind.UNKNOWN_SUBCOMMAND)
    assert_equal(
        e.text,
        "error: unrecognized subcommand 'lease'\n\nUsage: js [OPTIONS] <COMMAND>\n\nFor more information, try '--help'.\n",
    )
    assert_equal(e.exit_status, 2)
    var deeper = _raised(["help", "job", "lease"])
    assert_true(deeper.kind == CliErrorKind.UNKNOWN_SUBCOMMAND)
    assert_true(deeper.text.startswith("error: unrecognized subcommand 'lease'\n"))


def test_a_value_named_help_is_a_value() raises:
    # `help` after a flag that takes a value is its value, not the word.
    var e = _raised(["--server", "help"])
    assert_true(e.kind == CliErrorKind.MISSING_SUBCOMMAND)


def test_a_value_that_is_bad_before_help_is_refused_first() raises:
    var e = _raised(["job", "list", "--page-size", "many", "--help"])
    assert_true(e.kind == CliErrorKind.INVALID_VALUE)
    assert_equal(e.exit_status, 2)


def test_a_bare_program_prints_its_help_on_stderr_with_status_2() raises:
    var e = _raised(List[String]())
    assert_true(e.kind == CliErrorKind.HELP)
    assert_equal(e.exit_status, 2)
    assert_false(e.to_stdout())
    assert_equal(e.text, help_text(List[String]()))
    assert_true(e.text.find("Usage").or_else(-1) >= 0)


def test_a_bare_group_prints_its_help_on_stderr_with_status_2() raises:
    var names: List[String] = ["job", "host", "pool", "provider"]
    for i in range(len(names)):
        var e = _raised([names[i]])
        assert_true(e.kind == CliErrorKind.HELP)
        assert_equal(e.exit_status, 2)
        assert_false(e.to_stdout())
        assert_equal(e.text, help_text([names[i]]))
    var after_globals = _raised(["--server", "s", "job"])
    assert_equal(after_globals.text, help_text(["job"]))
    assert_equal(after_globals.exit_status, 2)


def main() raises:
    test_the_version_is_the_workspace_version()
    test_help_of_the_program_is_its_help_text()
    test_help_of_a_group_and_of_a_command_is_its_help_text()
    test_help_is_read_before_the_required_flags_are_checked()
    test_the_help_word_names_the_command_it_is_asked_about()
    test_help_of_a_word_that_names_nothing_is_an_unrecognized_subcommand()
    test_a_value_named_help_is_a_value()
    test_a_value_that_is_bad_before_help_is_refused_first()
    test_a_bare_program_prints_its_help_on_stderr_with_status_2()
    test_a_bare_group_prints_its_help_on_stderr_with_status_2()
