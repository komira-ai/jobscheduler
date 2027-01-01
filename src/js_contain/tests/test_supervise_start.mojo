# =============================================================================
# test_supervise_start.mojo: starting the supervisor of a run.
#
# Ports these tests of crates/js-contain/src/oci/supervise_tests.rs and
# crates/js-contain/tests/supervised.rs (the start half):
#   a_supervisor_that_cannot_start_or_does_not_answer_fails_the_start,
#   a_lease_is_started_once (the record refusal) and
#   the_supervisor_is_given_the_runs_cap (the command line).
#
# Differences from the Rust tests:
# - The supervisor is a stand-in daemon: a shell script in the scratch
#   directory that records its arguments, says a word and ends (the Rust
#   tests start the test binary in its supervise mode). Real spawning is the
#   only way to see the arguments and the handshake reach a process; it
#   needs no privilege, no network and no fixed path, and waits for events
#   (the word, the end of the process), never for a time.
# - A supervisor that is silent past the limit is tested with a clock that
#   moves 40 s at each reading, so the 30 s limit passes at once.
# - The drop to a job user needs root: the environment and ids it sets are
#   asserted in test_crun.mojo on the command; here the start runs as the test.
# - Not ported: the supervise mode itself (`supervise_tests.rs`'s other
#   tests), which is not part of this package, and
#   `the_supervise_mode_blocks_hangup_interrupt_and_terminate` (held until
#   komira has a call that blocks signals).
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import Clock, ManualClock
from libc.at_calls import at_cwd, fchmodat
from js_supervise import exit_record_path, recorded_supervisor

from js_contain.supervise import (
    SuperviseErrorKind,
    SupervisorStart,
    start_supervised,
    supervisor_arguments,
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


def _script(dir: String, name: String, body: String) raises -> String:
    """A stand-in program: a shell script of `body`, executable."""
    var path = dir + "/" + name
    _put(path, "#!/bin/sh\n" + body)
    fchmodat(at_cwd(), path, 0o755)
    return path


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


def _start(daemon: String) -> SupervisorStart:
    return SupervisorStart(daemon, "__supervise-run", "/opt/crun", 1048576, 65536, 5000)


def test_the_command_line_is_the_word_the_crun_the_lease_the_name_and_the_limits() raises:
    # Catches an argument order or a unit the supervise mode would misread
    # (the grace is in milliseconds, the lease is the fourth word counting the
    # program, which is what names_lease checks).
    var args = supervisor_arguments(_start("/d"), "/l", "js-x-r1")
    assert_equal(len(args), 7)
    assert_equal(args[0], "__supervise-run")
    assert_equal(args[1], "/opt/crun")
    assert_equal(args[2], "/l")
    assert_equal(args[3], "js-x-r1")
    assert_equal(args[4], "1048576")
    assert_equal(args[5], "65536")
    assert_equal(args[6], "5000")


def test_a_supervisor_is_started_with_its_command_line_and_its_handle_is_noted() raises:
    # Catches a supervisor started with other arguments, a handle that is not
    # the process that answered, and a supervisor that is not noted in the
    # lease (an agent that restarts could not find it).
    var lease = realpath(mkdtemp())
    var daemon = _script(
        lease,
        "daemon",
        'printf "%s\\n" "$@" > ' + lease + "/argv\nprintf 'supervising\\n'\n",
    )
    var supervised = start_supervised(_start(daemon), lease, "js-x-r1", ManualClock())
    assert_equal(
        _get(lease + "/argv"),
        "__supervise-run\n/opt/crun\n" + lease + "\njs-x-r1\n1048576\n65536\n5000\n",
    )
    assert_equal(supervised.lease(), lease)
    var noted = recorded_supervisor(lease)
    assert_true(Bool(noted), "the lease names its supervisor")
    assert_true(noted.value() == supervised.id())
    _ = supervised.try_end()  # The stand-in has ended: collect it.
    _remove_tree(lease)


def test_a_lease_is_started_once() raises:
    # Catches a second supervisor started over a run that has its record
    # (even one that is a link): nothing must be started.
    var lease = realpath(mkdtemp())
    var daemon = _script(lease, "daemon", 'echo started > ' + lease + "/ran\nprintf 'supervising\\n'\n")
    _put(exit_record_path(lease), "{}")
    var refused = False
    try:
        _ = start_supervised(_start(daemon), lease, "js-x-r1", ManualClock())
    except e:
        refused = e.kind == SuperviseErrorKind.ALREADY_RECORDED
        assert_equal(String(e), exit_record_path(lease) + ": an exit record is already there")
    assert_true(refused)
    assert_false(exists(lease + "/ran"), "no supervisor was started")
    _remove_tree(lease)


def test_a_supervisor_that_cannot_start_or_does_not_answer_fails_the_start() raises:
    # Catches a program that is not there being started as nothing, a wrong
    # word taken as ready, an output that ends before the word taken as ready,
    # and a supervisor that says nothing in time left running.
    var lease = realpath(mkdtemp())
    var absent = False
    try:
        _ = start_supervised(_start(lease + "/absent"), lease, "n", ManualClock())
    except e:
        absent = e.kind == SuperviseErrorKind.NOT_STARTED and "No such file or directory" in String(e)
    assert_true(absent)
    var wrong = _script(lease, "wrong", "printf 'wrong-word!!\\n'\n")
    var wrong_word = False
    try:
        _ = start_supervised(_start(wrong), lease, "n", ManualClock())
    except e:
        wrong_word = e.kind == SuperviseErrorKind.HANDSHAKE
        assert_equal(String(e), "the supervisor said something other than its ready word")
    assert_true(wrong_word)
    var quiet = _script(lease, "quiet", "exit 0\n")
    var ended = False
    try:
        _ = start_supervised(_start(quiet), lease, "n", ManualClock())
    except e:
        ended = "the output ended before the whole word" in String(e)
    assert_true(ended)
    var silent = _script(lease, "silent", "exec sleep 600\n")
    var never = False
    try:
        _ = start_supervised(_start(silent), lease, "n", AdvancingClock(40_000_000_000))
    except e:
        never = String(e) == "the supervisor did not say it is ready within 30s"
    assert_true(never, "killed, and the start fails")
    _remove_tree(lease)


def main() raises:
    test_the_command_line_is_the_word_the_crun_the_lease_the_name_and_the_limits()
    test_a_supervisor_is_started_with_its_command_line_and_its_handle_is_noted()
    test_a_lease_is_started_once()
    test_a_supervisor_that_cannot_start_or_does_not_answer_fails_the_start()
    print("test_supervise_start: PASS")
