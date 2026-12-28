# =============================================================================
# test_pfctl.mojo: the real runner of `pfctl`: a program started with the arguments and no shell, both streams
# captured.
#
# Ports the tests of crates/js-mac-provision/src/pfctl.rs:
# a_program_that_is_not_there_is_an_error and
# the_exit_code_and_both_streams_come_back.
#
# Differences from the Rust tests: the Rust test runs `ls` by name, and its runner searches the PATH; the Mojo
# runner uses the path as given, so the tests run the absolute `/bin/sh` (which komira's own supervisor tests rely
# on too) with a script. The program is an argument of `run`, not of the runner.
#
# Tests with no Rust counterpart: a_program_that_ends_by_a_signal_has_no_exit_code, the_program_reads_an_empty_input,
# a_program_that_fills_one_pipe_before_the_other_does_not_hang_the_run (no deadlock: it writes a megabyte to
# standard error before it writes to standard output), no_path_is_searched,
# a_program_that_may_not_run_is_a_permission_error and the_output_of_a_run_writes_its_code_and_streams (`Output`).
# =============================================================================

from std.os import remove, rmdir
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import IoError, Output, SystemPfctl


def _args(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _run_failure(program: String, args: List[String]) -> Optional[IoError]:
    """Why `program` could not be started, or empty when it ran."""
    var pf = SystemPfctl()
    try:
        _ = pf.run(program, args)
    except e:
        return Optional[IoError](e^)
    return None


def _script(text: String) -> List[String]:
    """The arguments that make `/bin/sh` run `text`."""
    return _args("-c", text)


def test_a_program_that_is_not_there_is_an_error() raises:
    """A program that does not exist is a `NOT_FOUND` error that names the program, not an `Output`."""
    var failure = _run_failure("/nonexistent/pfctl", _args("-sr", ""))
    assert_true(Bool(failure))
    assert_equal(failure.value().kind, IoError.NOT_FOUND)
    assert_true(failure.value().is_not_found())
    var message = String(failure.value())
    assert_true(message.startswith("cannot start /nonexistent/pfctl: "), message)
    assert_true(message.endswith("(errno 2)"), message)


def test_the_exit_code_and_both_streams_come_back() raises:
    """A run that exits 0 gives its standard output; one that exits 3 gives its code and both streams, and
    `combined` is the output, a newline and the error output."""
    var pf = SystemPfctl()
    var ok = pf.run("/bin/sh", _script("echo out-text"))
    assert_true(ok.success(), String("code ") + (String(ok.code.value()) if ok.code else String("none")) + ": " + ok.combined())
    assert_equal(ok.stdout, "out-text\n")
    assert_equal(ok.stderr, "")
    var bad = pf.run("/bin/sh", _script("echo out-1; echo err-1 >&2; exit 3"))
    assert_false(bad.success())
    assert_true(Bool(bad.code))
    assert_equal(bad.code.value(), 3)
    assert_equal(bad.stdout, "out-1\n")
    assert_equal(bad.stderr, "err-1\n")
    assert_equal(bad.combined(), "out-1\n\nerr-1\n")


def test_the_arguments_reach_the_program_as_given_and_no_shell_runs_them() raises:
    """An argument with a space, a quote or a `$` reaches the program whole: `/bin/sh -c` gets the script as one
    argument, and `$0` is its first word."""
    var pf = SystemPfctl()
    var args = List[String]()
    args.append("-c")
    args.append('printf "%s|%s" "$0" "$1"')
    args.append("a b")
    args.append("$HOME 'q'")
    var out = pf.run("/bin/sh", args)
    assert_equal(out.stdout, "a b|$HOME 'q'")


def test_a_program_that_ends_by_a_signal_has_no_exit_code() raises:
    """A program killed by a signal has no exit code and does not succeed."""
    var pf = SystemPfctl()
    var out = pf.run("/bin/sh", _script("kill -9 $$"))
    assert_false(Bool(out.code))
    assert_false(out.success())


def test_the_program_reads_an_empty_input() raises:
    """The program's standard input is the null device: `cat` ends at once, and what follows it runs."""
    var pf = SystemPfctl()
    var out = pf.run("/bin/sh", _script("cat; echo after"))
    assert_equal(out.stdout, "after\n")
    assert_true(out.success())


def test_a_program_that_fills_one_pipe_before_the_other_does_not_hang_the_run() raises:
    """A program that writes a megabyte to standard error before it writes to standard output is read to its end:
    both streams come back whole."""
    var pf = SystemPfctl()
    var line = String("x") * 52
    var script = "i=0; while [ $i -lt 20000 ]; do echo " + line + " >&2; i=$((i+1)); done; echo marker"
    var out = pf.run("/bin/sh", _script(script))
    assert_true(out.success())
    assert_equal(out.stdout, "marker\n")
    assert_equal(out.stderr.byte_length(), 20000 * 53)


def test_no_path_is_searched() raises:
    """A program named without a directory is not looked up on the PATH: it is not found."""
    var failure = _run_failure("sh", _script("exit 0"))
    assert_true(Bool(failure))
    assert_equal(failure.value().kind, IoError.NOT_FOUND)


def test_a_program_that_may_not_run_is_a_permission_error() raises:
    """A file with no execute permission is a `PERMISSION_DENIED` error that names the program."""
    var dir = mkdtemp()
    var path = dir + "/pfctl"
    Path(path).write_text("not a program")
    var failure = _run_failure(path, _args("-sr", ""))
    remove(path)
    rmdir(dir)
    assert_true(Bool(failure))
    assert_equal(failure.value().kind, IoError.PERMISSION_DENIED)
    assert_true(String(failure.value()).startswith("cannot start " + path + ": "))
    assert_true(String(failure.value()).endswith("(errno 13)"))


def test_the_output_of_a_run_writes_its_code_and_streams() raises:
    """An `Output` writes its exit code (or `signal`) and its two streams quoted, and equals one with the same
    parts."""
    var exited = Output(Optional[Int](2), String("a\n"), String("b"))
    assert_equal(String(exited), 'exit 2, stdout "a\\n", stderr "b"')
    var killed = Output(Optional[Int](), String(), String())
    assert_equal(String(killed), 'signal, stdout "", stderr ""')
    assert_true(exited == Output(Optional[Int](2), String("a\n"), String("b")))
    assert_false(exited == Output(Optional[Int](3), String("a\n"), String("b")))
    assert_false(exited == Output(Optional[Int](), String("a\n"), String("b")))
    assert_false(killed == exited)
    assert_false(exited == Output(Optional[Int](2), String("a"), String("b")))
    assert_false(exited == Output(Optional[Int](2), String("a\n"), String("c")))
    assert_true(killed == Output(Optional[Int](), String(), String()))
    assert_true(exited != killed)


def main() raises:
    test_a_program_that_is_not_there_is_an_error()
    test_the_exit_code_and_both_streams_come_back()
    test_the_arguments_reach_the_program_as_given_and_no_shell_runs_them()
    test_a_program_that_ends_by_a_signal_has_no_exit_code()
    test_the_program_reads_an_empty_input()
    test_a_program_that_fills_one_pipe_before_the_other_does_not_hang_the_run()
    test_no_path_is_searched()
    test_a_program_that_may_not_run_is_a_permission_error()
    test_the_output_of_a_run_writes_its_code_and_streams()
    print("test_pfctl: PASS")
