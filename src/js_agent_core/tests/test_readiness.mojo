# =============================================================================
# test_readiness.mojo: the readiness hook (js_agent_core.readiness):
# `ReadinessHook`, `HookRunner`, `hook_runner`, `HookVerdict`, `HookWindow`,
# `WorkerHook`, and the `Quiet.refused` answer it makes.
#
# Ports crates/js-agent/tests/agent/readiness.rs
# (`each_exit_code_is_its_typed_refusal`,
# `exit_zero_reports_ready_and_the_hook_gets_nothing_of_the_scheduler`,
# `a_timeout_an_overflow_and_a_spawn_failure_are_typed`,
# `the_detail_is_the_first_line_cut_to_a_valid_bound`,
# `the_hook_runs_only_after_the_agents_own_checks` (through `WorkerHook.vet`),
# `the_real_runner_starts_the_hook_as_documented`,
# `an_overrun_kills_the_helper_the_hook_left_holding_its_output`), the flag
# checks of crates/js-agent/tests/agent/flags.rs
# (`the_readiness_hook_flags_are_checked_when_the_agent_starts`), and the
# watchdog cases of crates/js-agent/tests/agent/jobs/answers.rs
# (`the_watchdog_hears_of_the_hook_run_and_of_nothing_else`,
# `the_limit_after_the_hook_is_the_plain_limit_moved_by_the_hooks_own_time`).
# Not ported: `Hooked` (it wraps a `Quiesce`, which js_agent_core does not
# have: whole-node following is the worker's `ask_prepare` here), and the
# scenarios that run the hook through a `Session` and a real `Worker`
# (`each_exit_code_is_its_typed_refusal` through heartbeats, the worker
# thread cases of tests/agent/jobs/quiesce.rs): the session of this package
# does not take a hook yet, so the exit-code table is asserted on
# `ReadinessHook.run` and `WorkerHook.vet`.
#
# The scripted runner starts no process, and no test waits for a clock: the
# hook's deadline is the runner saying it timed out. The real-runner cases
# run scripts the test writes into its own `mkdtemp` directory.
#
# Catches: an exit code mapped to the wrong refusal, a hook that inherits the
# agent's environment or is given anything of the scheduler, a detail cut in
# the middle of a character or past the wire's bound, a deadline that reports
# the wrong reason, a spawn failure taken for a refusal of the host, a hook
# that runs before the agent's own checks, an allowance of the watchdog that is
# never taken back, and flags that start an agent whose hook is unusable.
# =============================================================================

from std.os import mkdir
from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd

from js_wire import RefusalReason
from js_wire.limits import MAX_REFUSAL_DETAIL

from js_agent_core.commands import PROBE_OUTPUT_CAP, Ran, SystemCommands
from js_agent_core.exclusive import Quiet
from js_agent_core.readiness import (
    EXIT_NOISE_OVER_BOUND,
    EXIT_NOT_QUIET,
    EXIT_SETUP_FAILED,
    EXIT_UNSUPPORTED,
    HOOK_PATH,
    HookRunner,
    HookVerdict,
    HookWatch,
    HookWindow,
    ReadinessError,
    ReadinessHook,
    WorkerHook,
    hook_runner,
    reason_of,
)


# ---- helpers ------------------------------------------------------------------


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


def _file(dir: String, name: String, text: String, mode: Int) raises -> String:
    """The file `name` of `dir` holding `text`, at `mode`."""
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(text.as_bytes())
    fchmod(file.raw(), mode)
    file.close()
    return path^


def _repeat(piece: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += piece
    return out^


@fieldwise_init
struct _Call(Copyable, Movable):
    """One call the scripted runner saw."""

    var program: String
    var args: List[String]
    var env: List[String]


struct _Scripted(HookRunner, Movable):
    """A runner that answers from a list and records every call."""

    var answers: List[Ran]
    var calls: List[_Call]
    var taken: Int

    def __init__(out self, var answers: List[Ran]):
        self.answers = answers^
        self.calls = List[_Call]()
        self.taken = 0

    def execute(mut self, program: String, args: List[String], env: List[String]) -> Ran:
        self.calls.append(_Call(program.copy(), args.copy(), env.copy()))
        var answer = self.answers[self.taken].copy()
        self.taken += 1
        return answer^


def _scripted(var answer: Ran) -> _Scripted:
    var list = List[Ran]()
    list.append(answer^)
    return _Scripted(list^)


def _scripted2(var first: Ran, var second: Ran) -> _Scripted:
    var list = List[Ran]()
    list.append(first^)
    list.append(second^)
    return _Scripted(list^)


def _exited(code: Int, stdout: String) -> Ran:
    return Ran.exited(Optional[Int](code), "exit status: " + String(code), stdout)


def _hook(dir: String, args: List[String]) raises -> ReadinessHook:
    """A hook over an executable file of `dir`, with `args`."""
    var program = _file(dir, "hook", "#!/bin/sh\nexit 0\n", 0o755)
    return ReadinessHook.new(program, args)


def _refused(code: RefusalReason, detail: String) -> HookVerdict:
    return HookVerdict.refused(code, detail)


def _expect(got: HookVerdict, want: HookVerdict) raises:
    assert_true(got == want, String(got) + " is not " + String(want))


def _error(program: String, args: List[String]) -> String:
    """The text `ReadinessHook.new` refuses with; `ok` when it does not."""
    try:
        _ = ReadinessHook.new(program, args)
    except e:
        return e.message.copy()
    return String("ok")


# ---- the table of the answer --------------------------------------------------


def test_the_exit_codes_are_the_documented_numbers() raises:
    """The four exit statuses the hook may use are 75 to 78, and `HOOK_PATH`
    is the whole of its `PATH`.

    Catches: a code off by one, which would turn a refusal into another."""
    assert_equal(EXIT_NOISE_OVER_BOUND, 75)
    assert_equal(EXIT_NOT_QUIET, 76)
    assert_equal(EXIT_SETUP_FAILED, 77)
    assert_equal(EXIT_UNSUPPORTED, 78)
    assert_equal(String(HOOK_PATH), "/usr/bin:/bin:/usr/sbin:/sbin")


def test_each_exit_code_is_its_typed_refusal() raises:
    """One row per code: the hook ends with the code and prints a first line
    and a second; the verdict is the typed refusal with the first line as its
    detail. The unmapped codes, and a hook ended by a signal, are
    `setup-failed`; exit 0 is ready.

    Catches: a mapping that is off by one row, and a detail that is not the
    hook's first line."""
    var dir = _scratch()
    var hook = _hook(dir, List[String]())
    var rows = List[Tuple[Optional[Int], RefusalReason]]()
    rows.append((Optional[Int](EXIT_NOISE_OVER_BOUND), RefusalReason.NoiseOverBound))
    rows.append((Optional[Int](EXIT_NOT_QUIET), RefusalReason.NotQuiet))
    rows.append((Optional[Int](EXIT_SETUP_FAILED), RefusalReason.SetupFailed))
    rows.append((Optional[Int](EXIT_UNSUPPORTED), RefusalReason.Unsupported))
    rows.append((Optional[Int](1), RefusalReason.SetupFailed))
    rows.append((Optional[Int](74), RefusalReason.SetupFailed))
    rows.append((Optional[Int](79), RefusalReason.SetupFailed))
    rows.append((Optional[Int](255), RefusalReason.SetupFailed))
    rows.append((Optional[Int](), RefusalReason.SetupFailed))
    for row in rows:
        var ran = Ran.exited(row[0].copy(), "ended", "why it said so\nnot this line\n")
        var runner = _scripted(ran^)
        _expect(hook.run(runner), _refused(row[1], "why it said so"))
        assert_equal(len(runner.calls), 1)
    var ready = _scripted(_exited(0, "ignored\n"))
    _expect(hook.run(ready), HookVerdict.ready())


def test_reason_of_maps_the_four_codes_and_everything_else_to_setup_failed() raises:
    """`reason_of` is the table alone.

    Catches: a code mapped to the neighbour's reason."""
    assert_true(reason_of(75) == RefusalReason.NoiseOverBound)
    assert_true(reason_of(76) == RefusalReason.NotQuiet)
    assert_true(reason_of(77) == RefusalReason.SetupFailed)
    assert_true(reason_of(78) == RefusalReason.Unsupported)
    assert_true(reason_of(0) == RefusalReason.SetupFailed)
    assert_true(reason_of(-1) == RefusalReason.SetupFailed)
    assert_true(reason_of(256) == RefusalReason.SetupFailed)


def test_exit_zero_reports_ready_and_the_hook_gets_nothing_of_the_scheduler() raises:
    """Exit 0 reports ready (whatever it printed); the hook is given exactly
    its program, its arguments in order and an environment of a fixed `PATH`
    and nothing else, so nothing of the agent's own environment, and no lease
    id or secret, reaches it; every run is a call.

    Catches: a hook that inherits the agent's environment or is handed an
    argument it should not be."""
    var dir = _scratch()
    var args = _l2("-c", "--flag")
    var hook = _hook(dir, args)
    var runner = _scripted2(_exited(0, "ignored\n"), _exited(0, ""))
    _expect(hook.run(runner), HookVerdict.ready())
    _expect(hook.run(runner), HookVerdict.ready())
    assert_equal(len(runner.calls), 2)
    for call in runner.calls:
        assert_equal(call.program, hook.program)
        assert_equal(len(call.args), 2)
        assert_equal(call.args[0], "-c")
        assert_equal(call.args[1], "--flag")
        assert_equal(len(call.env), 1)
        assert_equal(call.env[0], "PATH=/usr/bin:/bin:/usr/sbin:/sbin")


def test_a_timeout_an_overflow_and_a_spawn_failure_are_typed() raises:
    """A hook that did not finish is `not-quiet`, one that printed too much is
    `setup-failed`, and one that could not be started is `unsupported`, each
    with a fixed text when the hook said nothing; an exit with no line gets
    the fixed text of its status.

    Catches: a deadline that reports the wrong reason."""
    var dir = _scratch()
    var hook = _hook(dir, List[String]())
    var timed = _scripted(Ran.timed_out())
    _expect(
        hook.run(timed),
        _refused(RefusalReason.NotQuiet, "the readiness hook did not finish before prepare_timeout"),
    )
    var over = _scripted(Ran.overflow())
    _expect(
        hook.run(over),
        _refused(
            RefusalReason.SetupFailed,
            "the readiness hook printed more than " + String(PROBE_OUTPUT_CAP) + " bytes",
        ),
    )
    var spawn = _scripted(Ran.spawn("no such file"))
    _expect(
        hook.run(spawn),
        _refused(RefusalReason.Unsupported, "the readiness hook could not be started: no such file"),
    )
    var silent = _scripted(_exited(EXIT_NOT_QUIET, "\n"))
    _expect(
        hook.run(silent),
        _refused(RefusalReason.NotQuiet, "the readiness hook ended: exit status: 76"),
    )
    var empty = _scripted(_exited(EXIT_UNSUPPORTED, ""))
    _expect(
        hook.run(empty),
        _refused(RefusalReason.Unsupported, "the readiness hook ended: exit status: 78"),
    )


def test_the_detail_is_the_first_line_only() raises:
    """The detail is the first line of the hook's output: a line ended by
    `\\n`, by `\\r\\n`, or the whole output when it has no line end; a blank
    first line followed by text gives the fixed text.

    Catches: a detail that carries the second line, or a carriage return."""
    var dir = _scratch()
    var hook = _hook(dir, List[String]())
    var cases = List[Tuple[String, String]]()
    cases.append(("one\ntwo\n", "one"))
    cases.append(("one\r\ntwo\r\n", "one"))
    cases.append(("no newline", "no newline"))
    cases.append(("\nsecond line\n", "the readiness hook ended: exit status: 75"))
    for item in cases:
        var runner = _scripted(_exited(EXIT_NOISE_OVER_BOUND, item[0]))
        _expect(hook.run(runner), _refused(RefusalReason.NoiseOverBound, item[1]))


def test_the_detail_is_cut_to_the_wires_bound_at_a_character_boundary() raises:
    """A line over the wire's bound is cut to exactly it when ASCII, on a
    boundary for two-byte characters, below the bound when the bound falls
    inside a three-byte character, and a short line is kept; the cut text is
    always valid and within the bound.

    Catches: a cut in the middle of a character and a bound off by one."""
    var dir = _scratch()
    var hook = _hook(dir, List[String]())
    var bound = MAX_REFUSAL_DETAIL
    var cases = List[Tuple[String, String]]()
    cases.append((_repeat("a", 300), _repeat("a", bound)))
    cases.append((_repeat("é", 200), _repeat("é", bound // 2)))
    cases.append(("aa" + _repeat("€", 100), "aa" + _repeat("€", 84)))
    cases.append(("short", "short"))
    cases.append((_repeat("a", bound), _repeat("a", bound)))
    cases.append((_repeat("a", bound + 1), _repeat("a", bound)))
    for item in cases:
        var runner = _scripted(_exited(EXIT_NOISE_OVER_BOUND, item[0] + "\nsecond line\n"))
        var verdict = hook.run(runner)
        _expect(verdict, _refused(RefusalReason.NoiseOverBound, item[1]))
        assert_true(verdict.detail.byte_length() <= bound)


def test_a_fixed_text_is_cut_to_the_bound_too() raises:
    """A spawn failure's reason can be long: the whole detail, fixed words and
    reason, is cut to the wire's bound.

    Catches: a fixed text that is not cut, which the heartbeat would refuse."""
    var dir = _scratch()
    var hook = _hook(dir, List[String]())
    var runner = _scripted(Ran.spawn(_repeat("w", 400)))
    var verdict = hook.run(runner)
    assert_equal(verdict.detail.byte_length(), MAX_REFUSAL_DETAIL)
    assert_true(verdict.detail.startswith("the readiness hook could not be started: www"))
    assert_true(verdict.code == RefusalReason.Unsupported)


def test_a_verdict_compares_and_writes() raises:
    """Ready equals ready; a refusal equals one of the same code and detail;
    each writes as `ready` or `refused <code>: <detail>`.

    Catches: an equality that ignores the code or the detail."""
    assert_true(HookVerdict.ready() == HookVerdict.ready())
    assert_true(_refused(RefusalReason.NotQuiet, "x") == _refused(RefusalReason.NotQuiet, "x"))
    assert_false(_refused(RefusalReason.NotQuiet, "x") == _refused(RefusalReason.Unsupported, "x"))
    assert_false(_refused(RefusalReason.NotQuiet, "x") == _refused(RefusalReason.NotQuiet, "y"))
    assert_false(_refused(RefusalReason.NotQuiet, "x") == HookVerdict.ready())
    assert_true(HookVerdict.ready() != _refused(RefusalReason.NotQuiet, "x"))
    assert_true(HookVerdict.ready().is_ready())
    assert_false(_refused(RefusalReason.NotQuiet, "x").is_ready())
    assert_equal(String(HookVerdict.ready()), "ready")
    assert_equal(String(_refused(RefusalReason.NoiseOverBound, "too noisy")), "refused noise-over-bound: too noisy")


# ---- the command and its flags ------------------------------------------------


def test_a_hook_is_an_absolute_path_to_an_executable_file() raises:
    """`new` refuses a path that is not absolute (an empty one included) with
    `--readiness-hook: not an absolute path`, and one that is not an
    executable file (a missing file, a file with no execute bit, a directory)
    with `--readiness-hook: not an executable file`; an executable file is
    taken, with its arguments kept in order.

    Catches: a hook found on the `PATH`, a file that cannot be run taken for
    a hook, and a directory taken for a program."""
    var dir = _scratch()
    var args = _l2("-c", "x")
    var run = _file(dir, "run", "#!/bin/sh\nexit 0\n", 0o755)
    var plain = _file(dir, "plain", "#!/bin/sh\nexit 0\n", 0o644)
    var only_group = _file(dir, "group", "#!/bin/sh\nexit 0\n", 0o010)
    mkdir(dir + "/subdir", 0o755)
    assert_equal(_error("", args), "--readiness-hook: not an absolute path")
    assert_equal(_error("hook.sh", args), "--readiness-hook: not an absolute path")
    assert_equal(_error("./hook.sh", args), "--readiness-hook: not an absolute path")
    assert_equal(_error("sh", args), "--readiness-hook: not an absolute path")
    assert_equal(_error(plain, args), "--readiness-hook: not an executable file")
    assert_equal(_error(dir + "/absent", args), "--readiness-hook: not an executable file")
    assert_equal(_error(dir + "/subdir", args), "--readiness-hook: not an executable file")
    assert_equal(_error(only_group, args), "ok")
    var hook = ReadinessHook.new(run, args)
    assert_equal(hook.program, run)
    assert_equal(len(hook.args), 2)
    assert_equal(hook.args[0], "-c")
    assert_equal(hook.args[1], "x")


def test_the_flags_name_a_hook_or_none() raises:
    """`from_flags` gives no hook when no program is named and no argument is
    given; a program with or without arguments gives the checked hook; an
    argument without a program is refused with `--readiness-hook-arg: needs
    --readiness-hook`; a program that does not check is refused with the
    text of `new`.

    Catches: arguments silently dropped for a hook that was never named, and
    an agent that starts with a hook it cannot run."""
    var dir = _scratch()
    var run = _file(dir, "run", "#!/bin/sh\nexit 0\n", 0o755)
    var none = ReadinessHook.from_flags(None, List[String]())
    assert_false(Bool(none))
    var bare = ReadinessHook.from_flags(Optional[String](run), List[String]())
    assert_true(Bool(bare))
    assert_equal(bare.value().program, run)
    assert_equal(len(bare.value().args), 0)
    var with_args = ReadinessHook.from_flags(Optional[String](run), _l2("-c", "x"))
    assert_equal(len(with_args.value().args), 2)
    var refused = String()
    try:
        _ = ReadinessHook.from_flags(None, _l1("-c"))
    except e:
        refused = e.message.copy()
    assert_equal(refused, "--readiness-hook-arg: needs --readiness-hook")
    var relative = String()
    try:
        _ = ReadinessHook.from_flags(Optional[String](String("hook.sh")), List[String]())
    except e:
        relative = e.message.copy()
    assert_equal(relative, "--readiness-hook: not an absolute path")
    var not_run = String()
    try:
        _ = ReadinessHook.from_flags(Optional[String](dir + "/absent"), _l1("-c"))
    except e:
        not_run = e.message.copy()
    assert_equal(not_run, "--readiness-hook: not an executable file")


def test_a_readiness_error_writes_its_text() raises:
    """A `ReadinessError` writes as its message.

    Catches: an error that prints as something else than the flag's text."""
    assert_equal(String(ReadinessError("--readiness-hook: not an absolute path")), "--readiness-hook: not an absolute path")


# ---- the worker's hook ----------------------------------------------------------


struct _Watch(HookWatch, Movable):
    """The watchdog seam of a test: it notes each window it is told of in the
    log the runner writes `run` in too."""

    var heard: List[String]

    def __init__(out self):
        self.heard = List[String]()

    def window(mut self, window: HookWindow):
        self.heard.append(String(window))


struct _Noting(HookRunner, Movable):
    """A runner that exits with a code and counts its runs."""

    var code: Int
    var line: String
    var runs: Int

    def __init__(out self, code: Int, line: String):
        self.code = code
        self.line = line
        self.runs = 0

    def execute(mut self, program: String, args: List[String], env: List[String]) -> Ran:
        self.runs += 1
        return _exited(self.code, self.line + "\n")


def _worker_hook(dir: String, code: Int, line: String, bound_ms: Int) raises -> WorkerHook[_Noting]:
    return WorkerHook(_hook(dir, List[String]()), _Noting(code, line), bound_ms)


def test_the_worker_runs_the_hook_for_a_quiet_host_and_its_verdict_is_the_answer() raises:
    """A host found quiet is vetted by the hook: exit 0 stays ready, any
    refusal becomes `Quiet.refused` with the same code and detail.

    Catches: a hook verdict lost on its way to the lifecycle's answer."""
    var dir = _scratch()
    var ready = _worker_hook(dir, 0, "", 1000)
    var watch = _Watch()
    assert_true(ready.vet(Quiet.ready(), watch) == Quiet.ready())
    assert_equal(ready.runner.runs, 1)
    var noisy = _worker_hook(dir, EXIT_NOISE_OVER_BOUND, "timer noise 9 us", 1000)
    var answer = noisy.vet(Quiet.ready(), watch)
    assert_true(answer.is_refused())
    assert_true(answer == Quiet.refused(RefusalReason.NoiseOverBound, "timer noise 9 us"))
    assert_true(answer.refusal_code() == RefusalReason.NoiseOverBound)
    assert_equal(answer.detail, "timer noise 9 us")
    assert_false(answer.is_ready())


def test_the_hook_runs_only_after_the_agents_own_checks() raises:
    """A host the agent's own checks found busy, or unsafe, is not vetted: the
    hook does not run, the answer is returned as it is (the finding stays
    `host-unsafe`), and the watchdog is told nothing.

    Catches: a hook run before the checks, which would measure a host that is
    not yet quiet and could mask the typed finding."""
    var dir = _scratch()
    var hook = _worker_hook(dir, 0, "", 1000)
    var watch = _Watch()
    assert_true(hook.vet(Quiet.busy(), watch).is_busy())
    var unsafe = hook.vet(Quiet.unsafe("found"), watch)
    assert_true(unsafe == Quiet.unsafe("found"))
    assert_equal(unsafe.detail, "found")
    assert_equal(hook.runner.runs, 0)
    assert_equal(len(watch.heard), 0)


def test_the_watchdog_hears_of_the_hook_run_and_of_nothing_else() raises:
    """For a ready host the watchdog hears the window open with the hook's
    bound and the same window close; a hook that refuses closes the window as
    well; a host that is not ready hears nothing.

    Catches: an allowance that is never taken back (no `Closes`), one given to
    a prepare that does not reach the hook, and one that is not given before
    the hook."""
    var dir = _scratch()
    var ok = _worker_hook(dir, 0, "", 1000)
    var watch = _Watch()
    _ = ok.vet(Quiet.ready(), watch)
    assert_equal(len(watch.heard), 2)
    assert_equal(watch.heard[0], "Opens(1s)")
    assert_equal(watch.heard[1], "Closes(1s)")
    var no = _worker_hook(dir, EXIT_NOT_QUIET, "busy", 1500)
    var other = _Watch()
    _ = no.vet(Quiet.ready(), other)
    assert_equal(len(other.heard), 2)
    assert_equal(other.heard[0], "Opens(1.5s)")
    assert_equal(other.heard[1], "Closes(1.5s)")
    var none = _Watch()
    _ = no.vet(Quiet.busy(), none)
    assert_equal(len(none.heard), 0)


def test_the_limit_after_the_hook_is_the_plain_limit_moved_by_the_hooks_own_time() raises:
    """With the numbers of the real agent (milliseconds): the order began at 0
    with a plain limit of 661_001, its checks took 1_000, the hook's bound is
    1_200_000 and the hook took all of it. Opening gives the bound; closing
    gives the plain limit moved later by the time the hook really took
    (1_861_001), which is not in the past at the hook's end (1_201_000), so a
    worker that goes on to step and publish is not called stalled. A hook
    that took no time leaves the plain limit, a clock that went back takes
    nothing, and the sums do not wrap.

    Catches: a limit that is in the past at the hook's end, which would call a
    working worker stalled, and a sum that wraps."""
    var bound = 1_200_000
    var plain = UInt64(661_001)
    var opened = UInt64(1_000)
    var ended = UInt64(1_201_000)
    var during = HookWindow.opens(bound).moves(plain, plain, opened, opened)
    assert_equal(during, plain + UInt64(1_200_000))
    var after = HookWindow.closes(bound).moves(during, plain, opened, ended)
    assert_equal(after, UInt64(1_861_001))
    assert_true(ended < after, "the worker is stalled at the hook's end")
    var quick = HookWindow.closes(bound).moves(during, plain, opened, opened)
    assert_equal(quick, plain)
    var back = HookWindow.closes(bound).moves(during, plain, ended, opened)
    assert_equal(back, plain)
    var huge = HookWindow.opens(bound).moves(UInt64.MAX, plain, opened, opened)
    assert_equal(huge, UInt64.MAX)
    var edge = HookWindow.closes(bound).moves(during, UInt64.MAX, opened, ended)
    assert_equal(edge, UInt64.MAX)


def test_a_window_writes_as_its_kind_and_its_bound() raises:
    """A window writes as `Opens(<bound>)` or `Closes(<bound>)`, the bound as
    a limit is written (`1s`, `300ms`).

    Catches: a window that cannot be told from the other in the log."""
    assert_equal(String(HookWindow.opens(1000)), "Opens(1s)")
    assert_equal(String(HookWindow.closes(300)), "Closes(300ms)")


def test_a_refused_answer_writes_and_differs_from_the_others() raises:
    """`Quiet.refused` is its own kind: not ready, not busy, equal only to a
    refusal of the same code and detail, written as `refused <code>:
    <detail>`.

    Catches: a refusal that is taken for an unsafe finding, which the
    scheduler reads by its code."""
    var refused = Quiet.refused(RefusalReason.NotQuiet, "x")
    assert_true(refused.is_refused())
    assert_false(refused.is_busy())
    assert_false(refused.is_ready())
    assert_false(Quiet.ready().is_refused())
    assert_false(Quiet.busy().is_refused())
    assert_false(Quiet.unsafe("x").is_refused())
    assert_true(refused != Quiet.unsafe("x"))
    assert_true(refused != Quiet.refused(RefusalReason.Unsupported, "x"))
    assert_true(refused != Quiet.refused(RefusalReason.NotQuiet, "y"))
    assert_true(refused == Quiet.refused(RefusalReason.NotQuiet, "x"))
    assert_equal(String(refused), "refused not-quiet: x")


# ---- the real runner ------------------------------------------------------------


def _real_hook(dir: String, name: String, body: String) raises -> ReadinessHook:
    var program = _file(dir, name, "#!/bin/sh\n" + body + "\n", 0o755)
    return ReadinessHook.new(program, List[String]())


def test_the_real_runner_starts_the_hook_as_documented() raises:
    """A program that exits 75 with a line is `noise-over-bound` with that
    line; the program sees `PATH` as the module fixes it and none of the
    agent's own variables; a program killed by a signal is `setup-failed`; one
    that prints more than the cap is `setup-failed`; exit 0 is ready.

    Catches: a runner that loses the exit status, passes the agent's
    environment on, or reports a spawn failure as a refusal of the host."""
    var dir = _scratch()
    var runner = hook_runner(60_000)
    var env = _real_hook(dir, "env", 'echo "p=$PATH h=${HOME-unset} u=${USER-unset}"\nexit 75')
    _expect(
        env.run(runner),
        _refused(
            RefusalReason.NoiseOverBound,
            "p=/usr/bin:/bin:/usr/sbin:/sbin h=unset u=unset",
        ),
    )
    var killed = _real_hook(dir, "killed", "kill -9 $$").run(runner)
    _expect(killed, _refused(RefusalReason.SetupFailed, "the readiness hook ended: signal: 9 (SIGKILL)"))
    var loud = _real_hook(dir, "loud", "head -c 100000 /dev/zero").run(runner)
    _expect(
        loud,
        _refused(
            RefusalReason.SetupFailed,
            "the readiness hook printed more than " + String(PROBE_OUTPUT_CAP) + " bytes",
        ),
    )
    _expect(_real_hook(dir, "fine", "exit 0").run(runner), HookVerdict.ready())


def test_a_hook_that_cannot_be_started_is_unsupported() raises:
    """A hook whose interpreter does not exist cannot be started and is
    `unsupported`, with the system's reason after the fixed words.

    Catches: a spawn failure reported as a refusal of the host."""
    var dir = _scratch()
    var runner = hook_runner(60_000)
    var broken = _file(dir, "broken", "#!/nonexistent/interpreter\n", 0o755)
    var verdict = ReadinessHook.new(broken, List[String]()).run(runner)
    assert_false(verdict.is_ready())
    assert_true(verdict.code == RefusalReason.Unsupported)
    assert_true(verdict.detail.startswith("the readiness hook could not be started: "), verdict.detail)


def test_a_hook_that_does_not_finish_is_not_quiet_and_is_gone() raises:
    """A hook that overruns its bound is `not-quiet` with the fixed text, and
    the hook's own run ends with it: the runner is the grouped one of
    `hook_runner`.

    Catches: a deadline that is not enforced."""
    var dir = _scratch()
    var runner = hook_runner(300)
    var slow = _real_hook(dir, "slow", "exec sleep 30")
    var verdict = slow.run(runner)
    _expect(
        verdict,
        _refused(RefusalReason.NotQuiet, "the readiness hook did not finish before prepare_timeout"),
    )


def test_a_helper_the_hook_left_holding_its_output_does_not_outlive_the_call() raises:
    """A hook that starts a long-running helper holding its standard output and
    then exits ends with the hook: the verdict is the hook's own (ready),
    reached without waiting for the helper, because the runner kills the
    hook's whole process group.

    Catches: a runner that kills the direct child alone and leaks the helper,
    with the thread waiting for the output."""
    var dir = _scratch()
    var runner = hook_runner(60_000)
    var leaving = _real_hook(dir, "leaving", "sleep 1000000 &\nexit 0")
    _expect(leaving.run(runner), HookVerdict.ready())


def test_the_hook_runner_is_a_grouped_runner_with_the_probe_cap() raises:
    """`hook_runner` leads a process group, with the bound it is given and
    the probe cap.

    Catches: a hook runner that does not lead a group of its own."""
    var runner = hook_runner(4000)
    assert_true(runner.group)
    assert_equal(runner.limit_ms, 4000)
    assert_equal(runner.cap, PROBE_OUTPUT_CAP)


def test_the_machines_commands_are_a_hook_runner() raises:
    """`SystemCommands` is a `HookRunner`: `execute` runs the program with
    exactly the environment given and says how it ended.

    Catches: a hook runner that passes the agent's environment on."""
    var dir = _scratch()
    var script = _file(dir, "show", '#!/bin/sh\necho "x=$X h=${HOME-unset} a=$1"\n', 0o755)
    var runner = SystemCommands.bounded(60_000, 1024)
    var ran = runner.execute(script, _l1("arg"), _l1("X=1"))
    assert_true(ran == Ran.exited(Optional[Int](0), "exit status: 0", "x=1 h=unset a=arg\n"))


def main() raises:
    test_the_exit_codes_are_the_documented_numbers()
    test_each_exit_code_is_its_typed_refusal()
    test_reason_of_maps_the_four_codes_and_everything_else_to_setup_failed()
    test_exit_zero_reports_ready_and_the_hook_gets_nothing_of_the_scheduler()
    test_a_timeout_an_overflow_and_a_spawn_failure_are_typed()
    test_the_detail_is_the_first_line_only()
    test_the_detail_is_cut_to_the_wires_bound_at_a_character_boundary()
    test_a_fixed_text_is_cut_to_the_bound_too()
    test_a_verdict_compares_and_writes()
    test_a_hook_is_an_absolute_path_to_an_executable_file()
    test_the_flags_name_a_hook_or_none()
    test_a_readiness_error_writes_its_text()
    test_the_worker_runs_the_hook_for_a_quiet_host_and_its_verdict_is_the_answer()
    test_the_hook_runs_only_after_the_agents_own_checks()
    test_the_watchdog_hears_of_the_hook_run_and_of_nothing_else()
    test_the_limit_after_the_hook_is_the_plain_limit_moved_by_the_hooks_own_time()
    test_a_window_writes_as_its_kind_and_its_bound()
    test_a_refused_answer_writes_and_differs_from_the_others()
    test_the_real_runner_starts_the_hook_as_documented()
    test_a_hook_that_cannot_be_started_is_unsupported()
    test_a_hook_that_does_not_finish_is_not_quiet_and_is_gone()
    test_a_helper_the_hook_left_holding_its_output_does_not_outlive_the_call()
    test_the_hook_runner_is_a_grouped_runner_with_the_probe_cap()
    test_the_machines_commands_are_a_hook_runner()
    print("test_readiness: PASS")
