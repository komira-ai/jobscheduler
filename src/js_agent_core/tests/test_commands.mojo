# =============================================================================
# test_commands.mojo: the machine's own commands (js_agent_core.commands:
# `SystemCommands`, `Ran`, `limit_text`), the program runner of
# crates/js-agent/src/facts.rs, over komira's `supervisor.run_with_timeout`.
#
# Ports the tests of crates/js-agent/tests/agent/facts.rs on the real runner
# (`the_system_runner_and_reader_report_success_and_failure`,
# `a_probe_that_never_answers_is_killed_and_collected`,
# `a_probe_that_prints_and_then_hangs_is_killed_and_collected`,
# `a_probe_that_prints_too_much_is_killed_and_collected`,
# `a_probe_that_prints_without_end_is_refused_at_the_cap`,
# `the_default_runner_caps_what_a_probe_may_print`,
# `the_system_runner_reads_both_streams_grouped_and_names_a_spawn_failure`),
# with the program of each a script the test writes into its own `mkdtemp`
# directory. (The runner without streams is `FakeCommands` of
# js_agent_host.fake; the SystemFiles tests are js_agent_host's.)
#
# The limits the cases give are inputs: a case that waits for its limit gives
# 300 ms, and no case asserts how long anything took, only how it ended.
#
# Catches: a runner that waits for ever on a program that hangs, one that
# gives up but leaves the program running, one that reads output without a
# bound, one that loses the exit status or reports a signal as an exit, one
# that passes the caller's environment on to a program given its own, an exit
# code taken for success, a spawn failure reported as an empty success, a
# helper left holding the output that holds the run, a stream that is lost
# when both are read, and the texts of the failures.
# =============================================================================

from std.os.path import realpath
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from libc.process_calls import Signal, kill
from libc.sys_error import Errno

from js_agent_core.commands import PROBE_LIMIT_MS, PROBE_OUTPUT_CAP, Ran, SystemCommands, limit_text

comptime _PATH = "PATH=/usr/bin:/bin"
"""The environment a script that starts another program is given."""


def _l1(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _l2(a: String, b: String) -> List[String]:
    var out = _l1(a)
    out.append(b)
    return out^


def _l4(a: String, b: String, c: String, d: String) -> List[String]:
    var out = _l2(a, b)
    out.append(c)
    out.append(d)
    return out^


def _scratch() raises -> String:
    return realpath(mkdtemp())


def _script(dir: String, name: String, body: String) raises -> String:
    """The executable script `name` of `dir`: `#!/bin/sh`, then `body`."""
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("#!/bin/sh\n" + body + "\n").as_bytes())
    fchmod(file.raw(), 0o755)
    file.close()
    return path^


def _pid_in(file: String) raises -> Int:
    return Int(Path(file).read_text().strip())


def _is_gone(pid: Int) -> Bool:
    """Whether no process has the id `pid`: a signal to it finds none."""
    try:
        kill(Int32(pid), Signal.TERM)
    except e:
        return e.errno == Errno.ESRCH
    return False


def _failure(mut runner: SystemCommands, program: String, args: List[String]) -> String:
    """What `run` raises; `ok` when it does not."""
    try:
        _ = runner.run(program, args)
    except e:
        return e.message.copy()
    return String("ok")


def _failure_in(mut runner: SystemCommands, program: String, args: List[String], env: List[String]) -> String:
    """What `run_in` raises; `ok` when it does not."""
    try:
        _ = runner.run_in(program, args, env)
    except e:
        return e.message.copy()
    return String("ok")


# ---- the program, ended or not ---------------------------------------------------


def test_the_runner_reports_what_a_program_printed_and_how_it_ended() raises:
    """A program that succeeds gives its output; one that exits with a status
    fails with an error that names it and says the status, and prints none of
    its output; one that is absent fails naming it.

    Catches: an exit code taken for success, output lost, and an error that
    does not say which program failed."""
    var dir = _scratch()
    var runner = SystemCommands()
    var ok = _script(dir, "ok", "echo recorded")
    assert_equal(runner.run(ok, List[String]()), "recorded\n")
    var failing = _script(dir, "failing", "echo loud output\nexit 3")
    assert_equal(_failure(runner, failing, List[String]()), failing + ": exit status: 3")
    var absent = dir + "/js-agent-no-such-program"
    var said = _failure(runner, absent, List[String]())
    assert_true(said.startswith(absent + ": "), said)
    assert_true(said.find("errno 2").or_else(-1) >= 0, said)


def test_a_program_is_given_its_arguments_in_order() raises:
    """The arguments reach the program as its argv, one each, a space or a
    quote inside one kept whole.

    Catches: arguments split, joined or reordered."""
    var dir = _scratch()
    var runner = SystemCommands()
    var echo = _script(dir, "echo", 'for a in "$@"; do echo "[$a]"; done')
    var got = runner.run(echo, _l4("one", "two words", "it's", ""))
    assert_equal(got, "[one]\n[two words]\n[it's]\n[]\n")


def test_run_in_gives_the_program_exactly_the_environment_it_is_given() raises:
    """With `run_in` the program's environment is exactly the entries given:
    the ones named are there, and a variable the caller has (`HOME`) is not.

    Catches: a runner that passes the caller's environment on to a program
    that was given its own."""
    var dir = _scratch()
    var runner = SystemCommands()
    var show = _script(dir, "show", 'echo "a=$A b=$B home=${HOME-unset}"')
    var got = runner.run_in(show, List[String](), _l2("A=1", "B=two words"))
    assert_equal(got, "a=1 b=two words home=unset\n")
    assert_equal(runner.run_in(show, List[String](), List[String]()), "a= b= home=unset\n")
    var ran = runner.ran(show, List[String](), Optional[List[String]](_l1("A=x")))
    assert_equal(ran, Ran.exited(Optional[Int](0), "exit status: 0", "a=x b= home=unset\n"))


def test_a_program_ended_by_a_signal_has_no_exit_code_and_says_the_signal() raises:
    """A program killed by a signal is `Exited` with no code and the text
    `signal: 9 (SIGKILL)`, and `run` fails with that text after its name.

    Catches: a signal reported as an exit status."""
    var dir = _scratch()
    var runner = SystemCommands()
    var killed = _script(dir, "killed", "kill -9 $$")
    assert_equal(runner.ran(killed, List[String](), None), Ran.exited(None, "signal: 9 (SIGKILL)", ""))
    assert_equal(_failure(runner, killed, List[String]()), killed + ": signal: 9 (SIGKILL)")


def test_the_exit_code_and_the_output_of_a_failing_program_are_kept_in_ran() raises:
    """`ran` of a program that prints and then exits with 7 says `Exited` with
    the code 7, the text `exit status: 7` and what it printed.

    Catches: a code or an output lost on the way to the caller (the readiness
    hook reads the first line of a refusal from it)."""
    var dir = _scratch()
    var runner = SystemCommands()
    var seven = _script(dir, "seven", "echo why it said so\necho second\nexit 7")
    var ran = runner.ran(seven, List[String](), None)
    assert_true(ran.is_exited())
    assert_true(Bool(ran.code))
    assert_equal(ran.code.value(), 7)
    assert_equal(ran.text, "exit status: 7")
    assert_equal(ran.stdout, "why it said so\nsecond\n")


# ---- the bounds ---------------------------------------------------------------


def test_a_program_that_never_answers_is_killed_and_collected() raises:
    """A program that never exits is given up on: the runner reports that it
    timed out, with the limit in the text, and the process is gone when it
    returns. The program says its pid and then sleeps for much longer than
    the test runs.

    Catches: a runner that waits for ever, and one that stops waiting but
    leaves the process running."""
    var dir = _scratch()
    var pid_file = dir + "/pid"
    var runner = SystemCommands.bounded(300, 4096)
    var hang = _script(dir, "hang", 'echo $$ > "$1"\nexec sleep 30')
    var env = _l1(_PATH)
    assert_equal(_failure_in(runner, hang, _l1(pid_file), env), hang + ": timed out after 300ms")
    assert_true(_is_gone(_pid_in(pid_file)), "still running")
    var ran = runner.ran(hang, _l1(pid_file), Optional[List[String]](env.copy()))
    assert_true(ran.is_timed_out())
    assert_true(_is_gone(_pid_in(pid_file)), "still running")


def test_a_program_that_prints_and_then_hangs_is_killed_and_collected() raises:
    """The same for a program that closes its output and then hangs: the
    output is complete but the exit never comes.

    Catches: a runner that takes the end of the output for the end of the
    program."""
    var dir = _scratch()
    var pid_file = dir + "/pid"
    var runner = SystemCommands.bounded(300, 4096)
    var hang = _script(dir, "hang", 'echo $$ > "$1"\necho partial\nexec >&-\nexec sleep 30')
    assert_equal(_failure_in(runner, hang, _l1(pid_file), _l1(_PATH)), hang + ": timed out after 300ms")
    assert_true(_is_gone(_pid_in(pid_file)), "still running")


def test_output_over_the_cap_is_a_failure_and_the_cap_is_inclusive() raises:
    """Output over the cap is a failure whose text says how much was allowed,
    for a program that prints and ends and for one that prints and hangs
    (which is killed and collected); exactly the cap is accepted.

    Catches: a cap off by one, an output read into memory without a bound,
    and a program left running behind a refusal."""
    var dir = _scratch()
    var pid_file = dir + "/pid"
    var runner = SystemCommands.bounded(500, 1024)
    var loud = _script(dir, "loud", 'echo $$ > "$1"\nhead -c 100000 /dev/zero\nexec sleep 30')
    var env = _l1(_PATH)
    var said = _failure_in(runner, loud, _l1(pid_file), env)
    assert_equal(said, loud + ": printed more than 1024 bytes")
    assert_true(_is_gone(_pid_in(pid_file)), "still running")
    var edge = SystemCommands.bounded(20_000, 5)
    var five = _script(dir, "five", "printf abcde")
    assert_equal(edge.run(five, List[String]()), "abcde")
    var six = _script(dir, "six", "printf abcdef")
    assert_equal(_failure(edge, six, List[String]()), six + ": printed more than 5 bytes")
    var ran = edge.ran(six, List[String](), None)
    assert_true(ran.is_overflow())


def test_a_program_that_prints_without_end_is_refused_as_too_chatty() raises:
    """A program that prints without end, and never exits, is refused as too
    chatty (not as timed out) once it has printed more than the cap, whatever
    the limit it also met.

    Catches: an overflow reported as a timeout, which would send the caller
    to the wrong reason."""
    var dir = _scratch()
    var runner = SystemCommands.bounded(400, 1024)
    var chatty = _script(dir, "chatty", "while :; do echo yyyyyyyyyyyyyyyy; done")
    assert_equal(_failure(runner, chatty, List[String]()), chatty + ": printed more than 1024 bytes")
    var ran = runner.ran(chatty, List[String](), None)
    assert_true(ran.is_overflow())


def test_the_default_runner_caps_what_a_program_may_print() raises:
    """The runner the program uses is bounded by default, by `PROBE_LIMIT_MS`
    and `PROBE_OUTPUT_CAP`: a program that prints a megabyte is refused
    instead of read into memory.

    Catches: a default that has no cap."""
    var dir = _scratch()
    var runner = SystemCommands()
    assert_equal(PROBE_LIMIT_MS, 10_000)
    assert_equal(PROBE_OUTPUT_CAP, 16 * 1024)
    assert_equal(runner.limit_ms, PROBE_LIMIT_MS)
    assert_equal(runner.cap, PROBE_OUTPUT_CAP)
    assert_false(runner.group)
    var big = _script(dir, "big", "head -c 1000000 /dev/zero")
    assert_equal(_failure_in(runner, big, List[String](), _l1(_PATH)), big + ": printed more than 16384 bytes")


def test_a_bounded_runner_and_a_grouped_one_keep_their_bounds() raises:
    """`bounded` and `grouped` keep the limit and the cap they are given, and
    `grouped` says it leads a process group of its own.

    Catches: a constructor that swaps the limit and the cap."""
    var bounded = SystemCommands.bounded(1500, 77)
    assert_equal(bounded.limit_ms, 1500)
    assert_equal(bounded.cap, 77)
    assert_false(bounded.group)
    var grouped = SystemCommands.grouped(2500, 88)
    assert_equal(grouped.limit_ms, 2500)
    assert_equal(grouped.cap, 88)
    assert_true(grouped.group)


def test_a_helper_left_holding_the_output_does_not_hold_the_run() raises:
    """A program that starts a long-running helper which keeps the output open
    and then exits is `Exited` with its own status, not timed out: what the
    program left in its process group is killed when it ends, so the output
    reaches its end. The limit is far above what the run takes.

    Catches: a runner that kills the direct child alone and leaks the helper
    (and waits for an output that never ends)."""
    var dir = _scratch()
    var pid_file = dir + "/helper"
    var runner = SystemCommands.grouped(20_000, 1024)
    var leaves = _script(dir, "leaves", 'sleep 1000000 &\necho $! > "$1"\necho done\nexit 0')
    var ran = runner.ran(leaves, _l1(pid_file), Optional[List[String]](_l1(_PATH)))
    assert_true(ran.is_exited(), "the run did not end with the program")
    assert_equal(ran.code.value(), 0)
    assert_equal(ran.stdout, "done\n")
    var plain = SystemCommands.bounded(20_000, 1024)
    var again = plain.ran(leaves, _l1(pid_file), Optional[List[String]](_l1(_PATH)))
    assert_true(again.is_exited(), "a bounded runner kills the group too")


# ---- a program that cannot start --------------------------------------------------


def test_a_program_that_cannot_be_started_is_a_spawn_failure_naming_it() raises:
    """A program that does not exist, and a script whose interpreter does not
    exist, are `Spawn` with the system's reason, and `run`, `run_in` and
    `run_streams` fail naming the program.

    Catches: a spawn failure reported as an empty success, or as a refusal of
    the host."""
    var dir = _scratch()
    var runner = SystemCommands.grouped(10_000, 1024)
    var missing = dir + "/js-agent-test-missing"
    var ran = runner.ran(missing, List[String](), None)
    assert_true(ran.is_spawn())
    assert_true(ran.text.find(missing).or_else(-1) >= 0, ran.text)
    assert_true(ran.text.find("errno 2").or_else(-1) >= 0, ran.text)
    assert_true(_failure(runner, missing, List[String]()).startswith(missing + ": "))
    assert_true(_failure_in(runner, missing, List[String](), List[String]()).startswith(missing + ": "))
    var broken = dir + "/broken"
    var file = RawWriteFd.open_truncate(broken)
    file.write_bytes(String("#!/nonexistent/interpreter\n").as_bytes())
    fchmod(file.raw(), 0o755)
    file.close()
    assert_true(runner.ran(broken, List[String](), None).is_spawn())
    var failed = String()
    try:
        _ = runner.run_streams(missing, List[String](), List[String](), 10, 10_000)
    except e:
        failed = e.message.copy()
    assert_true(failed.startswith(missing + ": "), failed)


# ---- the two streams ------------------------------------------------------------


def test_the_runner_reads_both_streams_of_a_program_grouped_or_not() raises:
    """`run_streams` reads both the standard output and the standard error of
    a program that exits with status 0, in a runner that leads a process group
    and in one that does not, with nothing dropped.

    Catches: a grouped runner that loses a stream."""
    var dir = _scratch()
    var both = _script(dir, "both", "echo out\necho err >&2")
    var grouped = SystemCommands.grouped(10_000, 1024)
    var streams = grouped.run_streams(both, List[String](), List[String](), 100, 10_000)
    assert_equal(String(unsafe_from_utf8=Span(streams.stdout)), "out\n")
    assert_equal(String(unsafe_from_utf8=Span(streams.stderr)), "err\n")
    assert_false(streams.dropped)
    var plain = SystemCommands()
    var again = plain.run_streams(both, List[String](), List[String](), 100, 10_000)
    assert_equal(String(unsafe_from_utf8=Span(again.stdout)), "out\n")
    assert_equal(String(unsafe_from_utf8=Span(again.stderr)), "err\n")


def test_a_stream_over_keep_is_cut_to_keep_bytes_and_says_it_was_dropped() raises:
    """A program that prints more than `keep` bytes on either stream is not an
    error: each stream is kept to `keep` bytes and `dropped` says so. A
    program whose output fits is kept whole, not marked.

    Catches: a program refused for talking, a stream kept past its bound, and
    a cut that is not told."""
    var dir = _scratch()
    var runner = SystemCommands()
    var talks = _script(dir, "talks", "printf abcdefgh\nprintf 12345678 >&2")
    var cut = runner.run_streams(talks, List[String](), List[String](), 5, 10_000)
    assert_equal(len(cut.stdout), 5)
    assert_equal(len(cut.stderr), 5)
    assert_true(cut.dropped)
    var fits = runner.run_streams(talks, List[String](), List[String](), 8, 10_000)
    assert_equal(String(unsafe_from_utf8=Span(fits.stdout)), "abcdefgh")
    assert_equal(String(unsafe_from_utf8=Span(fits.stderr)), "12345678")
    assert_false(fits.dropped)


def test_run_streams_gives_the_program_exactly_the_environment_given() raises:
    """The environment of `run_streams` is exactly the entries given.

    Catches: a streams call that passes the caller's environment on."""
    var dir = _scratch()
    var runner = SystemCommands()
    var show = _script(dir, "show", 'echo "a=$A home=${HOME-unset}"')
    var streams = runner.run_streams(show, List[String](), _l1("A=7"), 100, 10_000)
    assert_equal(String(unsafe_from_utf8=Span(streams.stdout)), "a=7 home=unset\n")


def test_run_streams_fails_for_a_status_and_for_the_limit_it_was_given() raises:
    """`run_streams` fails with the program's name and the status when it
    does not exit with 0, and with `timed out after <limit>` of the limit the
    call was given (not the runner's) when the program has not exited by
    then; the program is gone.

    Catches: a failing program taken for a success, and a limit of the
    runner's used where the call gave its own."""
    var dir = _scratch()
    var runner = SystemCommands()
    var two = _script(dir, "two", "echo no >&2\nexit 2")
    var said = String()
    try:
        _ = runner.run_streams(two, List[String](), List[String](), 100, 10_000)
    except e:
        said = e.message.copy()
    assert_equal(said, two + ": exit status: 2")
    var pid_file = dir + "/pid"
    var hang = _script(dir, "hang", 'echo $$ > "$1"\nexec sleep 30')
    var late = String()
    try:
        _ = runner.run_streams(hang, _l1(pid_file), _l1(_PATH), 100, 300)
    except e:
        late = e.message.copy()
    assert_equal(late, hang + ": timed out after 300ms")
    assert_true(_is_gone(_pid_in(pid_file)), "still running")


# ---- the words ------------------------------------------------------------------


def test_the_limit_is_written_as_rust_writes_a_duration() raises:
    """A limit is written in the text of a failure as Rust's `Duration` writes
    itself: milliseconds below a second, seconds with the fraction otherwise.

    Catches: a limit written in raw milliseconds, which is not the text the
    Rust agent gives."""
    assert_equal(limit_text(0), "0ns")
    assert_equal(limit_text(1), "1ms")
    assert_equal(limit_text(300), "300ms")
    assert_equal(limit_text(999), "999ms")
    assert_equal(limit_text(1000), "1s")
    assert_equal(limit_text(1001), "1.001s")
    assert_equal(limit_text(1500), "1.5s")
    assert_equal(limit_text(10_000), "10s")
    assert_equal(limit_text(61_000), "61s")


def test_a_ran_value_compares_and_writes() raises:
    """Two `Ran` values are equal when they ended the same way, and each writes
    as its way.

    Catches: an equality that ignores the status, the text or the output."""
    var a = Ran.exited(Optional[Int](1), "exit status: 1", "x")
    assert_true(a == Ran.exited(Optional[Int](1), "exit status: 1", "x"))
    assert_false(a == Ran.exited(Optional[Int](2), "exit status: 1", "x"))
    assert_false(a == Ran.exited(Optional[Int](1), "exit status: 2", "x"))
    assert_false(a == Ran.exited(Optional[Int](1), "exit status: 1", "y"))
    assert_false(a == Ran.exited(None, "exit status: 1", "x"))
    assert_true(Ran.timed_out() == Ran.timed_out())
    assert_false(Ran.timed_out() == Ran.overflow())
    assert_true(Ran.spawn("no such file") == Ran.spawn("no such file"))
    assert_false(Ran.spawn("no such file") == Ran.spawn("other"))
    assert_true(Ran.spawn("a") != Ran.timed_out())
    assert_equal(String(a), "exited(1, exit status: 1, x)")
    assert_equal(String(Ran.exited(None, "signal: 9 (SIGKILL)", "")), "exited(none, signal: 9 (SIGKILL), )")
    assert_equal(String(Ran.timed_out()), "timed out")
    assert_equal(String(Ran.overflow()), "overflow")
    assert_equal(String(Ran.spawn("no such file")), "spawn(no such file)")
    assert_true(Ran.exited(Optional[Int](0), "exit status: 0", "").is_exited())
    assert_false(Ran.overflow().is_exited())
    assert_false(Ran.exited(None, "", "").is_spawn())


def main() raises:
    test_the_runner_reports_what_a_program_printed_and_how_it_ended()
    test_a_program_is_given_its_arguments_in_order()
    test_run_in_gives_the_program_exactly_the_environment_it_is_given()
    test_a_program_ended_by_a_signal_has_no_exit_code_and_says_the_signal()
    test_the_exit_code_and_the_output_of_a_failing_program_are_kept_in_ran()
    test_a_program_that_never_answers_is_killed_and_collected()
    test_a_program_that_prints_and_then_hangs_is_killed_and_collected()
    test_output_over_the_cap_is_a_failure_and_the_cap_is_inclusive()
    test_a_program_that_prints_without_end_is_refused_as_too_chatty()
    test_the_default_runner_caps_what_a_program_may_print()
    test_a_bounded_runner_and_a_grouped_one_keep_their_bounds()
    test_a_helper_left_holding_the_output_does_not_hold_the_run()
    test_a_program_that_cannot_be_started_is_a_spawn_failure_naming_it()
    test_the_runner_reads_both_streams_of_a_program_grouped_or_not()
    test_a_stream_over_keep_is_cut_to_keep_bytes_and_says_it_was_dropped()
    test_run_streams_gives_the_program_exactly_the_environment_given()
    test_run_streams_fails_for_a_status_and_for_the_limit_it_was_given()
    test_the_limit_is_written_as_rust_writes_a_duration()
    test_a_ran_value_compares_and_writes()
    print("test_commands: PASS")
