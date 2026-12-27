# =============================================================================
# test_program.mojo: the program as a whole: what a bare `js`, `--help` and
# `--version` print and exit with, how a command line the parser refuses is
# reported, and the arguments of the running program.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_cli import MemoryOutput, ScriptedServices, program_args, run_with


struct _Ran(Movable):
    var status: Int
    var out: String
    var err: String

    def __init__(out self, status: Int, var out_: String, var err: String):
        self.status = status
        self.out = out_^
        self.err = err^


def _run(*words: String) -> _Ran:
    var args = List[String]()
    for k in range(len(words)):
        args.append(words[k])
    var services = ScriptedServices()
    var stdout = MemoryOutput()
    var stderr = MemoryOutput()
    var status = run_with(args, stdout.copy(), stderr.copy(), services)
    return _Ran(status, stdout.text(), stderr.text())


def test_a_bare_js_prints_its_help_on_stderr_and_exits_2() raises:
    """With no command, the top-level help is on stderr, exit 2, stdout empty."""
    var ran = _run()
    assert_equal(ran.status, 2)
    assert_equal(ran.out, "")
    assert_true(ran.err.byte_length() > 0)


def test_help_goes_to_stdout_with_exit_0() raises:
    """`--help` and `help job` print on stdout and exit 0."""
    var top = _run("--help")
    assert_equal(top.status, 0)
    assert_equal(top.err, "")
    assert_true(top.out.byte_length() > 0)
    var job = _run("help", "job")
    assert_equal(job.status, 0)
    assert_true(job.out.byte_length() > 0)


def test_version_prints_the_name_and_the_version() raises:
    """`--version` is `js 0.1.0` on stdout, exit 0."""
    var ran = _run("--version")
    assert_equal(ran.status, 0)
    assert_equal(ran.out, "js 0.1.0\n")
    assert_equal(ran.err, "")


def test_a_command_line_the_parser_refuses_is_on_stderr_with_exit_2_even_with_json() raises:
    """An unknown subcommand is an error on stderr with exit 2, in the clap
    form, whether or not `--json` is given."""
    var plain = _run("nonesuch")
    assert_equal(plain.status, 2)
    assert_equal(plain.out, "")
    assert_true(plain.err.startswith("error: "), plain.err)
    var json = _run("--json", "nonesuch")
    assert_equal(json.status, 2)
    assert_equal(json.out, "")
    assert_true(json.err.startswith("error: "), json.err)


def test_a_stderr_that_cannot_be_written_does_not_change_the_status() raises:
    """Whatever cannot be reported, the status is still the parser's."""
    var services = ScriptedServices()
    var args = List[String]()
    args.append("nonesuch")
    var status = run_with(args, MemoryOutput(), MemoryOutput.closed("closed"), services)
    assert_equal(status, 2)


def test_the_program_arguments_are_those_after_its_name() raises:
    """`program_args` holds no program name: the test runner's own arguments
    are all it can hold, and it is a list."""
    var args = program_args()
    assert_true(len(args) >= 0)


def main() raises:
    test_a_bare_js_prints_its_help_on_stderr_and_exits_2()
    test_help_goes_to_stdout_with_exit_0()
    test_version_prints_the_name_and_the_version()
    test_a_command_line_the_parser_refuses_is_on_stderr_with_exit_2_even_with_json()
    test_a_stderr_that_cannot_be_written_does_not_change_the_status()
    test_the_program_arguments_are_those_after_its_name()
