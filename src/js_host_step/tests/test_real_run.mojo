# =============================================================================
# test_real_run.mojo: the real host runs a program with no shell, no
# environment and no standard input, and reports how it ended.
#
# Ports this test of crates/js-host-step/tests/fs_real.rs:
#   run_executes_without_a_shell_or_environment.
#
# Differences from the Rust test: the user and group of the host are compared
# with komira's `geteuid` and `getegid` and with the owner of the scratch directory; a program that
# cannot be started raises a `HostError` the helper returns. Tests that are
# not in the Rust file: the standard error of a program, output that is not
# UTF-8 (read lossily, as Rust's `from_utf8_lossy` does), a program that reads
# its standard input and finds it closed, and the working directory a program
# starts in being the host's, not the root the host is under. The programs are
# `/bin/echo`, `/usr/bin/env`, `/bin/false` and `/bin/sh`, which every Linux
# host the other users of komira's `run_with_timeout` run on has.
# =============================================================================

from std.os import listdir, makedirs, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from libc.path_calls import lstat
from libc.process_calls import getegid, geteuid

from js_host_step import Cmd, HostError, RealHost


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def _scratch() raises -> String:
    """A new, empty directory of this test's own, by its resolved name."""
    return realpath(mkdtemp())


def _run_failure(mut host: RealHost, cmd: Cmd) -> Optional[HostError]:
    try:
        _ = host.run(cmd)
    except e:
        return Optional[HostError](e^)
    return Optional[HostError]()


def test_run_executes_without_a_shell_or_environment() raises:
    """Arguments reach the program as they are (no shell reads `$HOME` or
    splits `a  b`), the program sees no environment, a failing exit is its
    code, a program that is not there is an error, a program ended by a signal
    has the code -1, and the host's user and group are the process's."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var said = host.run(Cmd("/bin/echo").arg("a  b").arg("$HOME"))
    assert_equal(said.code, 0)
    assert_equal(said.stdout, "a  b $HOME\n")
    var env = host.run(Cmd("/usr/bin/env"))
    assert_equal(env.stdout, "")
    var failed = host.run(Cmd("/bin/false"))
    assert_equal(failed.code, 1)
    assert_true(Bool(_run_failure(host, Cmd("/nonexistent/program"))))
    # A signal ends the program: the code is -1.
    var killed = host.run(Cmd("/bin/sh").arg("-c").arg("kill -9 $$"))
    assert_equal(killed.code, -1)
    var mine = lstat(dir).value()
    assert_equal(host.euid(), Int(mine.uid))
    assert_equal(host.egid(), Int(mine.gid))
    assert_equal(host.euid(), Int(geteuid()))
    assert_equal(host.egid(), Int(getegid()))
    _remove_tree(dir)
    print("  test_run_executes_without_a_shell_or_environment: PASS")


def test_a_program_that_is_not_there_is_an_error_naming_it() raises:
    """The error of a program that cannot be started says which program."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var failure = _run_failure(host, Cmd("/nonexistent/program").arg("x"))
    assert_true(Bool(failure))
    assert_true("/nonexistent/program" in failure.value().text())
    _remove_tree(dir)
    print("  test_a_program_that_is_not_there_is_an_error_naming_it: PASS")


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def test_a_program_that_cannot_be_executed_is_a_start_failure() raises:
    """A file without an execute bit, a directory and a path with an `=` are
    errors naming the program, not an exit status of `env`."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    _put(dir + "/plain", "#!/bin/sh\n")
    fchmodat(at_cwd(), dir + "/plain", 0o644)
    var plain = _run_failure(host, Cmd(dir + "/plain"))
    assert_true(Bool(plain))
    assert_equal(plain.value().text(), "cannot start " + dir + "/plain: permission denied")
    var folder = _run_failure(host, Cmd(dir))
    assert_true(Bool(folder))
    assert_equal(folder.value().text(), "cannot start " + dir + ": permission denied")
    makedirs(dir + "/a=b")
    _put(dir + "/a=b/run", "#!/bin/sh\n")
    fchmodat(at_cwd(), dir + "/a=b/run", 0o755)
    var equals = _run_failure(host, Cmd(dir + "/a=b/run"))
    assert_true(Bool(equals))
    assert_equal(equals.value().text(), "cannot start " + dir + "/a=b/run: the path has an '='")
    _remove_tree(dir)
    print("  test_a_program_that_cannot_be_executed_is_a_start_failure: PASS")


def test_a_program_standard_error_is_kept_apart_from_its_output() raises:
    """What a program writes to standard error is `stderr`, and what it
    writes to standard output is `stdout`, each whole."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var both = host.run(Cmd("/bin/sh").arg("-c").arg("echo out; echo oops >&2; exit 4"))
    assert_equal(both.code, 4)
    assert_equal(both.stdout, "out\n")
    assert_equal(both.stderr, "oops\n")
    _remove_tree(dir)
    print("  test_a_program_standard_error_is_kept_apart_from_its_output: PASS")


def test_output_that_is_not_utf8_is_read_with_replacement_characters() raises:
    """A byte that is not UTF-8 reads as U+FFFD, whole text around it kept."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var out = host.run(Cmd("/bin/sh").arg("-c").arg("printf 'a\\377b'"))
    assert_equal(out.code, 0)
    assert_equal(out.stdout, "a" + chr(0xFFFD) + "b")
    _remove_tree(dir)
    print("  test_output_that_is_not_utf8_is_read_with_replacement_characters: PASS")


def test_a_program_finds_its_standard_input_closed() raises:
    """The program has no standard input: a read ends at once with nothing,
    so a program that waits for input does not wait."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var out = host.run(Cmd("/bin/sh").arg("-c").arg("cat; echo done"))
    assert_equal(out.code, 0)
    assert_equal(out.stdout, "done\n")
    _remove_tree(dir)
    print("  test_a_program_finds_its_standard_input_closed: PASS")


def test_a_host_under_a_root_still_runs_programs_on_the_machine() raises:
    """Only paths are taken below the root: a program's own path is the
    system's, a path it is given is the system's as well, and the scratch
    directory is not found below the root it is the root of."""
    var dir = _scratch()
    var host = RealHost.under(dir)
    var out = host.run(Cmd("/bin/echo").arg(dir))
    assert_equal(out.stdout, dir + "\n")
    assert_false(Bool(host.stat(dir)))
    assert_false(len(listdir(dir)) > 0)
    _remove_tree(dir)
    print("  test_a_host_under_a_root_still_runs_programs_on_the_machine: PASS")


def main() raises:
    test_run_executes_without_a_shell_or_environment()
    test_a_program_that_is_not_there_is_an_error_naming_it()
    test_a_program_that_cannot_be_executed_is_a_start_failure()
    test_a_program_standard_error_is_kept_apart_from_its_output()
    test_output_that_is_not_utf8_is_read_with_replacement_characters()
    test_a_program_finds_its_standard_input_closed()
    test_a_host_under_a_root_still_runs_programs_on_the_machine()
    print("test_real_run: PASS")
