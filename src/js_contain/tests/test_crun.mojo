# =============================================================================
# test_crun.mojo: the driver of `crun`: the arguments that reach the process,
# kill and delete with their waits and error texts, the state read, the job
# drop, and the production process seam on stand-in programs.
#
# Ports these tests of crates/js-contain/src/oci/crun_tests.rs:
#   a_status_is_the_exit_code_or_128_plus_the_signal,
#   the_job_drop_is_made_only_for_a_root_daemon_with_a_job_user,
#   a_failed_delete_is_an_error_unless_the_state_is_gone,
#   a_failed_kill_is_a_success_once_the_state_is_gone,
#   a_kill_before_the_container_is_recorded_reaches_it_once_it_is,
#   a_failed_kill_is_not_sent_again_unless_the_container_was_recorded_since,
#   the_second_kill_of_a_container_recorded_since_is_judged_as_the_first,
#   the_kill_of_an_ended_container_is_a_success,
#   the_wait_for_a_path_to_go_ends_at_once_or_at_the_limit,
#   the_wait_for_a_path_sees_it_go_after_a_pause,
#   the_wait_for_a_path_gives_up_at_the_limit_by_the_clock,
#   the_wait_for_an_absent_path_does_not_pause,
#   a_crun_that_does_not_end_is_killed_and_fails and
#   the_environment_scrub_is_applied_to_every_program_started;
# and of crates/js-contain/tests/oci_runner.rs:
#   a_container_is_signalled_and_removed_by_name,
#   the_container_pid_is_what_crun_state_says,
#   a_read_back_that_cannot_be_made_is_an_error and
#   a_runtime_that_cannot_be_run_is_an_error_not_an_exit (the texts).
#
# Differences from the Rust tests:
# - The driver's calls are made on a scripted `CrunProcess` that records each
#   command and plays the effects a stand-in `crun` script has in the Rust
#   tests (writing the status file, removing the state directory), so the
#   waits of kill and delete are decided by files in a scratch directory and
#   by a manual clock a test's sleeper moves: no test sleeps or measures time.
#   The production process is tested separately on stand-in scripts written to
#   the scratch directory (`#!/bin/sh`, mode 0755), with absolute paths.
# - An operating-system failure reads `(errno N)` where Rust has `(os error N)`
#   (komira's libc text), and the environment scrub is the `env` value.
# - The job drop that changes ids needs root: it is asserted on the command the
#   driver hands the process (its environment, `drop` and working directory),
#   not by running a process as another user.
# - Not ported: the pidfd tests (`a_crun_is_killed_and_the_call_fails_when_
#   there_is_no_pidfd`: no pidfd step here), `a_dropped_crun_is_reaped_..` and
#   `the_wait_for_a_child_is_bounded_..` (the asynchronous run is not part of
#   this module), `the_drop_stops_at_the_first_failing_call` (the id calls are
#   komira's `LaunchedChild`), `the_pipe_io_has_nothing_to_close_..` (no `Io`
#   hook) and `the_real_pause_returns`.
# =============================================================================

from std.os import listdir, makedirs, remove, rmdir
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import Clock, ManualClock
from oci_runtime import CrunExit
from retry import RecordingSleeper, Sleeper
from libc.at_calls import at_cwd, fchmodat

from js_contain.crun import (
    CrunCommand,
    CrunDriver,
    CrunError,
    CrunErrorKind,
    CrunProcess,
    CrunRun,
    JobDrop,
    JobIds,
    SystemCrunProcess,
    child_spec_of,
    code_of,
    exit_status_text,
    wait_gone,
    wait_recorded,
)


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


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _get(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _joined(args: List[String]) -> String:
    var out = String()
    for i in range(len(args)):
        if i > 0:
            out += " "
        out += args[i]
    return out^


# --- replies ----------------------------------------------------------------


def _exit(code: Int32, stdout: String = "", stderr: String = "") -> CrunRun:
    return CrunRun.Ended(CrunExit(Optional[Int32](code), None), stdout, stderr)


def _cannot_start(why: String) -> CrunRun:
    return CrunRun.NotStarted(why)


def _signalled(signal: Int32) -> CrunRun:
    return CrunRun.Ended(CrunExit(None, Optional[Int32](signal)), "", "")


struct Step(Copyable, Movable):
    """What one call of the scripted process does: the reply it gives, a file
    it writes and a tree it removes first (what a stand-in `crun` script does
    as it runs)."""

    var reply: CrunRun
    var write_file: String
    var remove_tree: String

    def __init__(
        out self,
        var reply: CrunRun,
        var write_file: String = "",
        var remove_tree: String = "",
    ):
        self.reply = reply^
        self.write_file = write_file^
        self.remove_tree = remove_tree^


struct ScriptedCrun(CrunProcess, Movable):
    """A `CrunProcess` that plays its steps in order (the last repeats) and
    records every command and limit it is given."""

    var steps: List[Step]
    var commands: List[CrunCommand]
    var limits: List[Int]

    def __init__(out self, var steps: List[Step]):
        self.steps = steps^
        self.commands = List[CrunCommand]()
        self.limits = List[Int]()

    def capture(mut self, command: CrunCommand, limit_ms: Int) -> CrunRun:
        self.commands.append(command.copy())
        self.limits.append(limit_ms)
        var at = len(self.commands) - 1
        if at >= len(self.steps):
            at = len(self.steps) - 1
        try:
            if self.steps[at].write_file.byte_length() > 0:
                _put(self.steps[at].write_file, "running")
            if self.steps[at].remove_tree.byte_length() > 0:
                _remove_tree(self.steps[at].remove_tree)
        except:
            pass  # A step that cannot do its effect gives its reply all the same.
        return self.steps[at].reply.copy()


def _one(var reply: CrunRun) -> ScriptedCrun:
    var steps = List[Step]()
    steps.append(Step(reply^))
    return ScriptedCrun(steps^)


struct TickingSleeper(Sleeper, Movable):
    """A sleeper that moves a manual clock by what it is asked to sleep, and
    records it: a wait that is bounded by the clock ends with no real time."""

    var clock: ManualClock
    var slept: List[Int64]

    def __init__(out self, var clock: ManualClock):
        self.clock = clock^
        self.slept = List[Int64]()

    def sleep_ms(mut self, ms: Int64) raises:
        self.slept.append(ms)
        self.clock.advance_ns(UInt64(ms) * 1_000_000)


struct AdvancingClock(Clock, Movable):
    """A clock that moves by `step_ns` each time it is read."""

    var inner: ManualClock
    var step_ns: UInt64

    def __init__(out self, step_ns: UInt64):
        self.inner = ManualClock()
        self.step_ns = step_ns

    def now_ns(self) -> UInt64:
        self.inner.advance_ns(self.step_ns)
        return self.inner.now_ns()


struct GoneAtFirstPause(Sleeper, Movable):
    """A sleeper that removes a directory when it is first asked to sleep."""

    var path: String
    var pauses: Int

    def __init__(out self, var path: String):
        self.path = path^
        self.pauses = 0

    def sleep_ms(mut self, ms: Int64) raises:
        self.pauses += 1
        if self.pauses == 1:
            rmdir(self.path)


def _lease() raises -> String:
    return realpath(mkdtemp())


def _driver() -> CrunDriver:
    return CrunDriver("/opt/crun")


def _state(lease: String, id: String) raises -> String:
    """Makes the state directory of the container `id` (as crun makes it)."""
    var dir = lease + "/crun/" + id
    makedirs(dir)
    return dir


# --- status words, drop, arguments ------------------------------------------


def test_a_status_is_the_exit_code_or_128_plus_the_signal() raises:
    # Catches a killed crun read as an exit code of 0 or as its raw status (a
    # container killed by the OOM killer is 137), and a status text that is
    # not the one the errors carry.
    assert_equal(code_of(CrunExit.from_wait_status(3 << 8)), Int32(3))
    assert_equal(code_of(CrunExit.from_wait_status(0)), Int32(0))
    assert_equal(code_of(CrunExit.from_wait_status(9)), Int32(137))
    assert_equal(code_of(CrunExit.from_wait_status(15)), Int32(143))
    assert_equal(exit_status_text(CrunExit.from_wait_status(1 << 8)), "exit status: 1")
    assert_equal(exit_status_text(CrunExit.from_wait_status(9)), "signal: 9 (SIGKILL)")
    assert_equal(exit_status_text(CrunExit.from_wait_status(15)), "signal: 15 (SIGTERM)")
    assert_equal(exit_status_text(CrunExit.from_wait_status(31)), "signal: 31 (SIGSYS)")
    assert_equal(exit_status_text(CrunExit.from_wait_status(40)), "signal: 40 (SIG40)")


def test_the_job_drop_is_made_only_for_a_root_daemon_with_a_job_user() raises:
    # Catches a drop for a daemon that is not root (it may not change ids), for
    # a job user that is root (the container would run as the daemon), and one
    # whose environment is not PATH then HOME.
    var path = Optional[String]("/usr/bin")
    assert_false(Bool(JobDrop.of(None, path, 0)))
    assert_false(Bool(JobDrop.of(Optional[JobIds](JobIds(900, 900)), path, 1000)))
    assert_false(Bool(JobDrop.of(Optional[JobIds](JobIds(0, 0)), path, 0)))
    assert_false(Bool(JobDrop.of(Optional[JobIds](JobIds(0, 900)), path, 0)))
    assert_false(Bool(JobDrop.of(Optional[JobIds](JobIds(900, 0)), path, 0)))
    var drop = JobDrop.of(Optional[JobIds](JobIds(900, 901)), path, 0).value().copy()
    assert_equal(drop.uid, UInt32(900))
    assert_equal(drop.gid, UInt32(901))
    var env = drop.environment()
    assert_equal(len(env), 2)
    assert_equal(env[0], "PATH=/usr/bin")
    assert_equal(env[1], "HOME=/")
    var no_path = JobDrop.of(Optional[JobIds](JobIds(900, 901)), None, 0).value().copy()
    assert_equal(no_path.path, "", "no PATH given: empty")
    assert_true(no_path == JobDrop(900, 901, ""))


def test_the_environment_is_the_callers_or_the_drops_and_never_both() raises:
    # Catches the caller's environment leaking into a command that drops to
    # the job user (Rust clears it after the scrub), a command that has no
    # working directory of `/` under a drop, and one that loses the caller's
    # environment when it does not drop.
    var lease = _lease()
    var clock = ManualClock()
    var sleeper = RecordingSleeper()
    var plain = CrunDriver("/opt/crun", Optional[List[String]](["A=1"]))
    var proc = _one(_exit(0))
    plain.delete_blocking(lease, "c", proc, clock, sleeper, 0)
    assert_equal(len(proc.commands[0].env.value()), 1)
    assert_equal(proc.commands[0].env.value()[0], "A=1")
    assert_false(Bool(proc.commands[0].drop))
    var dropped = CrunDriver(
        "/opt/crun",
        Optional[List[String]](["A=1", "TOKEN=secret"]),
        JobDrop.of(Optional[JobIds](JobIds(900, 901)), Optional[String]("/p"), 0),
    )
    var proc2 = _one(_exit(0))
    dropped.delete_blocking(lease, "c", proc2, clock, sleeper, 0)
    var env = proc2.commands[0].env.value().copy()
    assert_equal(_joined(env), "PATH=/p HOME=/", "exactly PATH then HOME")
    assert_true(Bool(proc2.commands[0].drop))
    var spec = child_spec_of(proc2.commands[0])
    assert_true(spec.has_cwd)
    assert_equal(spec.cwd, "/")
    assert_equal(len(spec.env), 2)
    var daemon = dropped.as_daemon()
    var proc3 = _one(_exit(0))
    daemon.delete_blocking(lease, "c", proc3, clock, sleeper, 0)
    assert_false(Bool(proc3.commands[0].drop), "as the daemon: no drop")
    assert_equal(_joined(proc3.commands[0].env.value()), "A=1 TOKEN=secret", "and its own environment")
    _remove_tree(lease)


def test_the_arguments_reach_the_process() raises:
    # Catches an argument list that is not the one crun is given by the Rust
    # driver: the global options first, the log only for the kill, the signal
    # a number, delete forced, and the helper run on the state alone.
    var lease = _lease()
    var proc = _one(_exit(0, '{"pid": 5}'))
    var clock = ManualClock()
    var sleeper = RecordingSleeper()
    var driver = _driver()
    driver.kill(lease, "lease-1-2", 15, proc, clock, sleeper)
    driver.delete_blocking(lease, "lease-1-2", proc, clock, sleeper)
    _ = driver.pid(lease, "lease-1-2", proc)
    driver.run_helper_blocking(lease + "/crun", "helper-1", lease + "/bundle", proc)
    assert_equal(len(proc.commands), 4)
    assert_equal(
        _joined(proc.commands[0].args),
        "--root " + lease + "/crun --log " + lease + "/crun.log --log-format json kill lease-1-2 15",
    )
    assert_equal(_joined(proc.commands[1].args), "--root " + lease + "/crun delete --force lease-1-2")
    assert_equal(_joined(proc.commands[2].args), "--root " + lease + "/crun state lease-1-2")
    assert_equal(
        _joined(proc.commands[3].args),
        "--root " + lease + "/crun run --bundle " + lease + "/bundle helper-1",
    )
    for i in range(4):
        assert_equal(proc.commands[i].program, "/opt/crun")
    assert_equal(
        _joined(driver.run_arguments(lease, "lease-1-2")),
        "--root " + lease + "/crun --log " + lease + "/crun.log --log-format json run --bundle "
        + lease + "/bundle lease-1-2",
    )
    assert_equal(CrunDriver.state_dir(lease), lease + "/crun")
    assert_equal(CrunDriver.log_path(lease), lease + "/crun.log")
    _remove_tree(lease)


def test_a_path_or_an_id_crun_would_refuse_is_refused_before_it_is_run() raises:
    # Catches a relative lease or an id that crun would read as an option
    # being run, and a refusal that does not name the runtime.
    var proc = _one(_exit(0))
    var clock = ManualClock()
    var sleeper = RecordingSleeper()
    var relative = False
    try:
        _driver().kill("relative", "id", 15, proc, clock, sleeper)
    except e:
        relative = e.kind == CrunErrorKind.REFUSED
        assert_equal(
            String(e),
            "crun /opt/crun: oci_runtime: the state folder 'relative/crun' is not an absolute path",
        )
    assert_true(relative)
    var option = False
    try:
        _driver().kill("/l", "-x", 15, proc, clock, sleeper)
    except e:
        option = String(e) == "crun /opt/crun: oci_runtime: '-x' is not a container id"
    assert_true(option)
    assert_equal(len(proc.commands), 0, "nothing was run")


# --- delete -----------------------------------------------------------------


def test_a_failed_delete_is_an_error_unless_the_state_is_gone() raises:
    # Catches a delete that failed because the state was already gone being an
    # error (a crun run killed with its container deletes its own state), and
    # one that failed for another reason being swallowed.
    var lease = _lease()
    var clock = ManualClock()
    var sleeper = RecordingSleeper()
    var ok = _one(_exit(0))
    _driver().delete_blocking(lease, "c", ok, clock, sleeper, 0)
    var lost_race = _one(_exit(1, "", "no such container\n"))
    _driver().delete_blocking(lease, "c", lost_race, clock, sleeper, 0)
    _ = _state(lease, "c")
    var failing = _one(_exit(1, "", "no such container\n"))
    var failed = False
    try:
        _driver().delete_blocking(lease, "c", failing, clock, sleeper, 0)
    except e:
        failed = e.kind == CrunErrorKind.FAILED
        assert_equal(String(e), "crun delete: exit status: 1: no such container")
    assert_true(failed)
    var silent = _one(_cannot_start("Permission denied (errno 13)"))
    var not_run = False
    try:
        _driver().delete_blocking(lease, "c", silent, clock, sleeper, 0)
    except e:
        not_run = e.kind == CrunErrorKind.NOT_RUN
        assert_equal(String(e), "run /opt/crun: Permission denied (errno 13)")
    assert_true(not_run)
    var timed_out = _one(CrunRun.TimedOut())
    var slow = False
    try:
        _driver().delete_blocking(lease, "c", timed_out, clock, sleeper, 0)
    except e:
        slow = e.kind == CrunErrorKind.TIMED_OUT
        assert_equal(String(e), "crun delete: did not finish within 120s")
    assert_true(slow)
    assert_equal(ok.limits[0], 120_000, "a delete is given the call limit")
    _remove_tree(lease)


def test_a_delete_that_loses_the_race_waits_for_the_state_to_go() raises:
    # Catches a delete that gives up on the first look at a state that is
    # being removed, and waits that are not bounded by the clock.
    var lease = _lease()
    var state = _state(lease, "c")
    var proc = _one(_exit(1, "", "gone"))
    var clock = ManualClock()
    var sleeper = GoneAtFirstPause(state)
    _driver().delete_blocking(lease, "c", proc, clock, sleeper, 3000)
    assert_equal(sleeper.pauses, 1, "it waited once, then saw the state go")
    _remove_tree(lease)


# --- kill -------------------------------------------------------------------


def test_a_failed_kill_is_a_success_once_the_state_is_gone() raises:
    # Catches a kill of a container that ended as it came (its state is gone)
    # reported as a failure, a crun that cannot be run hidden, and the failure
    # text of a container that stays.
    var lease = _lease()
    var clock = ManualClock()
    var sleeper = RecordingSleeper()
    var ok = _one(_exit(0))
    _driver().kill(lease, "c", 15, ok, clock, sleeper, 0)
    var refusing = _one(_exit(1))
    _driver().kill(lease, "c", 15, refusing, clock, sleeper, 0)
    for with_state in range(2):
        if with_state == 1:
            _ = _state(lease, "c")
        var failed = False
        var again = _one(_cannot_start("Permission denied (errno 13)"))
        try:
            _driver().kill(lease, "c", 15, again, clock, sleeper, 0)
        except e:
            failed = e.kind == CrunErrorKind.NOT_RUN
            assert_equal(String(e), "crun kill: Permission denied (errno 13)")
        assert_true(failed)
    var stays = _one(_exit(1))
    var stayed = False
    try:
        _driver().kill(lease, "c", 15, stays, clock, sleeper, 0)
    except e:
        stayed = e.kind == CrunErrorKind.FAILED
        assert_equal(
            String(e),
            'crun kill: Runc command failed: status=exit status: 1, stdout="", stderr=""',
        )
    assert_true(stayed)
    _remove_tree(lease)


def test_a_kill_before_the_container_is_recorded_reaches_it_once_it_is() raises:
    # Catches a kill sent while the state has no status file failing the lease
    # (crun run records the container after it started it), and a kill that is
    # not sent again once the record is there.
    var lease = _lease()
    var state = _state(lease, "c")
    var steps = List[Step]()
    steps.append(Step(_exit(1), state + "/status"))
    steps.append(Step(_exit(0)))
    var proc = ScriptedCrun(steps^)
    var clock = ManualClock()
    var sleeper = TickingSleeper(clock.copy())
    _driver().kill(lease, "c", 15, proc, clock, sleeper, 3000)
    assert_equal(len(proc.commands), 2, "refused once, then sent once it is recorded")
    assert_equal(_joined(proc.commands[0].args), _joined(proc.commands[1].args))
    _remove_tree(lease)


def test_a_failed_kill_is_not_sent_again_unless_the_container_was_recorded_since() raises:
    # Catches a second kill of a container that was recorded before the first
    # (the first read the file: the second would fail the same way), and one of
    # a container that stays unrecorded.
    var lease = _lease()
    var state = _state(lease, "c")
    _put(state + "/status", "running")
    var clock = ManualClock()
    var sleeper = TickingSleeper(clock.copy())
    var recorded = _one(_exit(1))
    var one = False
    try:
        _driver().kill(lease, "c", 15, recorded, clock, sleeper, 10)
    except e:
        one = e.kind == CrunErrorKind.FAILED
    assert_true(one)
    assert_equal(len(recorded.commands), 1, "recorded before the kill: one call")
    remove(state + "/status")
    var unrecorded = _one(_exit(1))
    var two = False
    try:
        _driver().kill(lease, "c", 15, unrecorded, clock, sleeper, 10)
    except e:
        two = e.kind == CrunErrorKind.FAILED
    assert_true(two)
    assert_equal(len(unrecorded.commands), 1, "never recorded: one call")
    _remove_tree(lease)


def test_the_second_kill_of_a_container_recorded_since_is_judged_as_the_first() raises:
    # Catches a second kill judged by the first's failure (its text, or its
    # success once the state is gone), and a second crun that cannot be run
    # reported as the first's failure.
    var lease = _lease()
    var state = _state(lease, "c")
    var clock = ManualClock()
    var sleeper = TickingSleeper(clock.copy())
    var gone_steps = List[Step]()
    gone_steps.append(Step(_exit(1), state + "/status"))
    gone_steps.append(Step(_exit(1), "", state))
    var gone = ScriptedCrun(gone_steps^)
    _driver().kill(lease, "c", 15, gone, clock, sleeper, 3000)
    assert_equal(len(gone.commands), 2, "the state went with the second kill")
    state = _state(lease, "c")
    var stays_steps = List[Step]()
    stays_steps.append(Step(_exit(1), state + "/status"))
    stays_steps.append(Step(_exit(3)))
    var stays = ScriptedCrun(stays_steps^)
    var failed = False
    try:
        _driver().kill(lease, "c", 15, stays, clock, sleeper, 20)
    except e:
        failed = "exit status: 3" in String(e) and String(e).startswith("crun kill: ")
    assert_true(failed, "the second failure is the one reported")
    assert_equal(len(stays.commands), 2)
    remove(state + "/status")
    var lost_steps = List[Step]()
    lost_steps.append(Step(_exit(1), state + "/status"))
    lost_steps.append(Step(_cannot_start("Permission denied (errno 13)")))
    var lost = ScriptedCrun(lost_steps^)
    var unrunnable = False
    try:
        _driver().kill(lease, "c", 15, lost, clock, sleeper, 20)
    except e:
        unrunnable = e.kind == CrunErrorKind.NOT_RUN and String(e) == "crun kill: Permission denied (errno 13)"
    assert_true(unrunnable)
    _remove_tree(lease)


def test_the_kill_of_an_ended_container_is_a_success() raises:
    # Catches the default waits failing a kill of a container that has no
    # state: it returns at once, without a pause.
    var lease = _lease()
    var proc = _one(_exit(1))
    var clock = ManualClock()
    var sleeper = RecordingSleeper()
    _driver().kill(lease, "c", 15, proc, clock, sleeper)
    assert_equal(len(sleeper.slept), 0)
    assert_equal(len(proc.commands), 1)
    _remove_tree(lease)


# --- the waits --------------------------------------------------------------


def test_the_wait_for_a_path_to_go_ends_at_once_or_at_the_limit() raises:
    # Catches a wait that does not look at all at a limit of 0, and one that
    # does not say a present path stays.
    var dir = _lease()
    var clock = ManualClock()
    var sleeper = RecordingSleeper()
    assert_true(wait_gone(dir + "/absent", 0, clock, sleeper))
    assert_false(wait_gone(dir, 0, clock, sleeper))
    assert_equal(len(sleeper.slept), 0)
    assert_true(wait_recorded(dir + "/absent", 0, clock, sleeper), "a gone state is settled")
    assert_false(wait_recorded(dir, 0, clock, sleeper), "a state with no status is not")
    _put(dir + "/status", "x")
    assert_true(wait_recorded(dir, 0, clock, sleeper))
    _remove_tree(dir)


def test_the_wait_for_a_path_sees_it_go_after_a_pause() raises:
    # Catches a wait that does not look again after its pause.
    var dir = _lease()
    var gone = dir + "/sub"
    makedirs(gone)
    var sleeper = GoneAtFirstPause(gone)
    assert_true(wait_gone(gone, 3000, ManualClock(), sleeper))
    assert_equal(sleeper.pauses, 1)
    _remove_tree(dir)


def test_the_wait_for_a_path_gives_up_at_the_limit_by_the_clock() raises:
    # Catches a wait that is bounded by anything but the clock it is given: the
    # clock moves a second at each reading, the limit is three, and the path
    # stays: two pauses, then false.
    var dir = _lease()
    var sleeper = RecordingSleeper()
    assert_false(wait_gone(dir, 3000, AdvancingClock(1_000_000_000), sleeper))
    assert_equal(len(sleeper.slept), 2)
    assert_equal(sleeper.slept[0], Int64(10))
    _remove_tree(dir)


def test_the_wait_for_an_absent_path_does_not_pause() raises:
    # Catches a pause before the first look.
    var dir = _lease()
    var sleeper = RecordingSleeper()
    assert_true(wait_gone(dir + "/absent", 3000, ManualClock(), sleeper))
    assert_equal(len(sleeper.slept), 0)
    _remove_tree(dir)


# --- state ------------------------------------------------------------------


def test_the_container_pid_is_what_crun_state_says() raises:
    # Catches a pid read from anything but the state's pid member, and a pid
    # that does not fit a process id accepted.
    var lease = _lease()
    var proc = _one(_exit(0, '{"ociVersion":"1.0","id":"c","pid":4242,"status":"running"}\n'))
    assert_equal(_driver().pid(lease, "c", proc), UInt64(4242))
    assert_equal(_driver().container_pid(lease, "c", proc), UInt32(4242))
    var big = _one(_exit(0, '{"pid":4294967296}'))
    var refused = False
    try:
        _ = _driver().container_pid(lease, "c", big)
    except e:
        refused = e.kind == CrunErrorKind.BAD_STATE
        assert_equal(String(e), "crun state: pid 4294967296 is not a pid")
    assert_true(refused)
    _remove_tree(lease)


def test_a_read_back_that_cannot_be_made_is_an_error() raises:
    # Catches a state with no pid read as pid 0, the text of the refusal (the
    # trimmed state in Rust's debug quotes), and each way the call fails.
    var lease = _lease()
    var no_pid = _one(_exit(0, '{"status":"stopped"}\n'))
    var bad = False
    try:
        _ = _driver().pid(lease, "c", no_pid)
    except e:
        bad = e.kind == CrunErrorKind.BAD_STATE
        assert_equal(String(e), 'crun state: no pid in "{\\"status\\":\\"stopped\\"}"')
    assert_true(bad)
    var junk = _one(_exit(0, "not json\n"))
    var junk_text = String()
    try:
        _ = _driver().pid(lease, "c", junk)
    except e:
        junk_text = String(e)
    assert_equal(junk_text, 'crun state: no pid in "not json"')
    var failing = _one(_exit(3, "", "oops\n"))
    var failed = String()
    try:
        _ = _driver().pid(lease, "c", failing)
    except e:
        failed = String(e)
    assert_equal(failed, "crun state: exit status: 3: oops")
    var absent = _one(_cannot_start("No such file or directory (errno 2)"))
    var absent_text = String()
    try:
        _ = _driver().pid(lease, "c", absent)
    except e:
        absent_text = String(e)
    assert_equal(absent_text, "run /opt/crun: No such file or directory (errno 2)")
    var slow = _one(CrunRun.TimedOut())
    var slow_text = String()
    try:
        _ = _driver().pid(lease, "c", slow)
    except e:
        slow_text = String(e)
    assert_equal(slow_text, "crun state: did not finish within 120s")
    var signalled = _one(_signalled(9))
    var killed = String()
    try:
        _ = _driver().pid(lease, "c", signalled)
    except e:
        killed = String(e)
    assert_equal(killed, "crun state: signal: 9 (SIGKILL): ")
    _remove_tree(lease)


# --- the production process -------------------------------------------------


def _script(dir: String, name: String, body: String) raises -> String:
    """A stand-in program: a shell script of `body`, executable."""
    var path = dir + "/" + name
    _put(path, "#!/bin/sh\n" + body)
    fchmodat(at_cwd(), path, 0o755)
    return path


def _system() -> SystemCrunProcess[ManualClock, RecordingSleeper]:
    return SystemCrunProcess[ManualClock, RecordingSleeper](ManualClock(), RecordingSleeper())


def test_a_command_is_run_with_its_arguments_and_what_it_prints_is_collected() raises:
    # Catches arguments that do not reach the program, stdout and stderr
    # mixed or lost, and an exit code that is not the program's.
    var dir = _lease()
    var program = _script(dir, "stand-in", 'printf "%s|" "$@"\necho oops >&2\nexit 3\n')
    var args = List[String]()
    args.append("a b")
    args.append("--log-format")
    var command = CrunCommand(program, args^, None, None)
    var system = _system()
    var run = system.capture(command, 120_000)
    assert_true(run.started)
    assert_false(run.timed_out)
    assert_equal(run.exit.code.value(), Int32(3))
    assert_equal(run.stdout, "a b|--log-format|")
    assert_equal(run.stderr, "oops\n")
    _remove_tree(dir)


def test_the_environment_given_is_the_whole_environment() raises:
    # Catches the daemon's environment reaching a command that was given its
    # own (a token in the daemon's environment would reach the container's
    # runtime).
    var dir = _lease()
    var program = _script(dir, "stand-in", 'echo "${A-unset}|${HOME-unset}"\n')
    var env = Optional[List[String]](["A=1"])
    var command = CrunCommand(program, List[String](), env^, None)
    var system = _system()
    var run = system.capture(command, 120_000)
    assert_equal(run.stdout, "1|unset\n")
    _remove_tree(dir)


def test_a_program_killed_by_a_signal_ends_as_that_signal() raises:
    # Catches a killed program read as an exit code.
    var dir = _lease()
    var program = _script(dir, "stand-in", "kill -9 $$\n")
    var system = _system()
    var run = system.capture(CrunCommand(program, List[String](), None, None), 120_000)
    assert_true(run.started)
    assert_false(Bool(run.exit.code))
    assert_equal(run.exit.signal.value(), Int32(9))
    assert_equal(code_of(run.exit), Int32(137))
    _remove_tree(dir)


def test_a_program_that_cannot_be_run_says_why() raises:
    # Catches a program that is not there read as an exit, and the words of
    # the failure lost.
    var dir = _lease()
    var system = _system()
    var run = system.capture(CrunCommand(dir + "/absent", List[String](), None, None), 120_000)
    assert_false(run.started)
    assert_true("No such file or directory" in run.why, run.why)
    assert_true("(errno 2)" in run.why, run.why)
    var plain = _script(dir, "plain", "exit 0\n")
    fchmodat(at_cwd(), plain, 0o644)
    var refused = system.capture(CrunCommand(plain, List[String](), None, None), 120_000)
    assert_false(refused.started)
    assert_true("(errno 13)" in refused.why, refused.why)
    _remove_tree(dir)


def test_a_crun_that_does_not_end_is_killed_and_fails() raises:
    # Catches a command that is waited for without end: at a limit of 0 (the
    # clock has not moved) the command is killed and the run says so.
    var dir = _lease()
    var program = _script(dir, "stand-in", "exec sleep 600\n")
    var system = _system()
    var run = system.capture(CrunCommand(program, List[String](), None, None), 0)
    assert_true(run.started)
    assert_true(run.timed_out)
    _remove_tree(dir)


def test_the_driver_runs_the_real_process_with_the_arguments_it_is_given() raises:
    # Catches the argument lists not reaching a process (every call of the
    # driver is checked on a scripted process; this one is on a real one):
    # the kill of a lease's container, its delete and its state.
    var dir = _lease()
    var record = dir + "/seen"
    var program = _script(
        dir,
        "crun",
        'printf "%s\\n" "$*" >> ' + record + '\nif [ "$3" = "state" ]; then echo \'{"pid":77}\'; fi\n',
    )
    var driver = CrunDriver(program)
    var system = _system()
    var clock = ManualClock()
    var sleeper = RecordingSleeper()
    driver.kill(dir, "js-x-r1", 15, system, clock, sleeper)
    driver.delete_blocking(dir, "js-x-r1", system, clock, sleeper)
    assert_equal(driver.pid(dir, "js-x-r1", system), UInt64(77))
    var seen = _get(record)
    assert_equal(
        seen,
        "--root " + dir + "/crun --log " + dir + "/crun.log --log-format json kill js-x-r1 15\n"
        + "--root " + dir + "/crun delete --force js-x-r1\n"
        + "--root " + dir + "/crun state js-x-r1\n",
    )
    _remove_tree(dir)


def main() raises:
    test_a_status_is_the_exit_code_or_128_plus_the_signal()
    test_the_job_drop_is_made_only_for_a_root_daemon_with_a_job_user()
    test_the_environment_is_the_callers_or_the_drops_and_never_both()
    test_the_arguments_reach_the_process()
    test_a_path_or_an_id_crun_would_refuse_is_refused_before_it_is_run()
    test_a_failed_delete_is_an_error_unless_the_state_is_gone()
    test_a_delete_that_loses_the_race_waits_for_the_state_to_go()
    test_a_failed_kill_is_a_success_once_the_state_is_gone()
    test_a_kill_before_the_container_is_recorded_reaches_it_once_it_is()
    test_a_failed_kill_is_not_sent_again_unless_the_container_was_recorded_since()
    test_the_second_kill_of_a_container_recorded_since_is_judged_as_the_first()
    test_the_kill_of_an_ended_container_is_a_success()
    test_the_wait_for_a_path_to_go_ends_at_once_or_at_the_limit()
    test_the_wait_for_a_path_sees_it_go_after_a_pause()
    test_the_wait_for_a_path_gives_up_at_the_limit_by_the_clock()
    test_the_wait_for_an_absent_path_does_not_pause()
    test_the_container_pid_is_what_crun_state_says()
    test_a_read_back_that_cannot_be_made_is_an_error()
    test_a_command_is_run_with_its_arguments_and_what_it_prints_is_collected()
    test_the_environment_given_is_the_whole_environment()
    test_a_program_killed_by_a_signal_ends_as_that_signal()
    test_a_program_that_cannot_be_run_says_why()
    test_a_crun_that_does_not_end_is_killed_and_fails()
    test_the_driver_runs_the_real_process_with_the_arguments_it_is_given()
    print("test_crun: PASS")
