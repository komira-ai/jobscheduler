# =============================================================================
# test_supervised.mojo: the handle on a supervised run and the handshake that
# starts it.
#
# Ports these tests of crates/js-supervise/src/tests.rs, in their order:
#   a_run_has_no_end_until_its_record_is_there,
#   a_supervisor_that_is_gone_without_a_record_failed_the_run,
#   forcing_a_run_ends_its_supervisor_and_waits_for_it,
#   a_record_that_cannot_be_read_ends_the_run_in_failure,
#   a_supervisor_that_does_not_say_it_is_ready_fails_the_start,
#   a_supervisor_silent_past_the_limit_is_killed_and_the_start_fails,
#   an_adopted_run_reads_the_record_of_the_lease_it_was_given,
#   each_failed_handshake_says_why_in_full and
#   looking_at_a_run_whose_supervisor_ended_collects_the_supervisor.
#
# Differences from the Rust tests: the waiting is synchronous and goes through a
# `Sleeper` the test passes in (Rust's `wait` and `force` are `async` and sleep
# on `tokio`), so a test that waits releases its stand-in from the sleeper's
# first call and no real time passes; the handshake's deadline comes from a
# `Clock` the test passes in. A stand-in supervisor is `/bin/sh` started with
# komira's `LaunchedChild` on pipes of the test's: stdin is a pipe whose write
# end the test holds (closing it releases the child, in place of Rust's fifo),
# stdout the pipe the handshake reads. The child that cannot be run (Rust's
# `no-such-program`) is refused by `LaunchedChild.spawn` before any handshake.
# A test that waits for the end of a stand-in waits for that event (the end of
# the process) and measures no time.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink, realpath
from std.sys.info import CompilationTarget
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import Clock, ManualClock
from retry import RecordingSleeper, Sleeper
from supervisor import ChildSpec, ChildStdio, ExitInfo, Launch, LaunchedChild, SIGKILL, process_identity
from supervisor.proc_ffi import proc_close, proc_pipe

from js_supervise import (
    ExitRecord,
    GONE,
    HandshakeError,
    LogTail,
    READY,
    READY_WAIT_MS,
    RunEnd,
    SUPERVISED_POLL_MS,
    StreamTail,
    Supervised,
    SupervisorId,
    duration_text,
    exit_record_path,
    write_record,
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


def _scratch() raises -> String:
    """A new, empty directory of this test's own, by its resolved name."""
    return realpath(mkdtemp())


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _a_record() -> ExitRecord:
    return ExitRecord(
        RunEnd.Exited(7),
        LogTail(StreamTail(_bytes("out\n"), 4, False), StreamTail(_bytes("err\n"), 9, True)),
        UInt64(1234),
    )


struct StandIn(Movable):
    """A stand-in supervisor: `/bin/sh` running a script, in a process group of
    its own, on pipes of the test's. `hold` is the write end of its stdin (the
    shell's `read` returns once it is closed) and `out` the read end of its
    stdout."""

    var child: LaunchedChild
    var hold: Int32
    var out: Int32
    var done: Bool

    def __init__(out self, var child: LaunchedChild, hold: Int32, out_fd: Int32):
        self.child = child^
        self.hold = hold
        self.out = out_fd
        self.done = False

    def wait(mut self) -> ExitInfo:
        """Waits for the child to end and collects it."""
        self.done = True
        return self.child.wait_exit()

    def pid(self) -> Int32:
        return self.child.pid()

    def release(mut self):
        """Closes the child's stdin: its `read` returns."""
        if self.hold >= 0:
            proc_close(self.hold)
            self.hold = -1

    def finish(mut self):
        """Ends what is left of the stand-in and collects it."""
        if not self.done:
            _ = self.child.signal_group(SIGKILL)
            _ = self.wait()
        self.release()
        if self.out >= 0:
            proc_close(self.out)
            self.out = -1


def _start(script: String, argument: String = "") raises -> StandIn:
    """Starts `/bin/sh -c script [argument]` in a process group of its own."""
    var input_read = Int32(-1)
    var input_write = Int32(-1)
    var output_read = Int32(-1)
    var output_write = Int32(-1)
    if proc_pipe(input_read, input_write) != 0 or proc_pipe(output_read, output_write) != 0:
        raise Error("pipe failed")
    var spec = ChildSpec.shell(script)
    if argument.byte_length() > 0:
        spec.with_arg(argument)
    var launch = Launch(ChildStdio(input_read, output_write, output_write))
    launch.set_new_session()
    var child = LaunchedChild()
    var pid = child.spawn(spec, launch)
    proc_close(input_read)
    proc_close(output_write)
    if pid <= 0:
        proc_close(input_write)
        proc_close(output_read)
        raise Error("spawn failed: " + String(pid))
    return StandIn(child^, input_write, output_read)



# A stand-in that says its ready word and then waits for its stdin to close.
comptime _HOLDS = "printf 'supervising\\n'; read nothing"
# A stand-in that says its ready word and ends.
comptime _SAYS_READY = "printf 'supervising\\n'"


struct ReleasingSleeper(Sleeper, Movable):
    """A sleeper that moves no time: it records each wait, and on the `after`th
    one writes the exit record of `lease` and closes the descriptor `release`
    (the stand-in's stdin), as a supervisor does that has finished its run."""

    var lease: String
    var release: Int32
    var after: Int
    var slept: List[Int64]

    def __init__(out self, lease: String, release: Int32, after: Int):
        self.lease = lease
        self.release = release
        self.after = after
        self.slept = List[Int64]()

    def sleep_ms(mut self, ms: Int64) raises:
        self.slept.append(ms)
        if len(self.slept) == self.after:
            write_record(self.lease, _a_record())
            if self.release >= 0:
                proc_close(self.release)


struct AdvancingClock(Clock, Movable):
    """A clock that moves by `step_ns` each time it is read, so that a deadline
    passes between two reads and not with real time."""

    var inner: ManualClock
    var step_ns: UInt64

    def __init__(out self, step_ns: UInt64):
        self.inner = ManualClock()
        self.step_ns = step_ns

    def now_ns(self) -> UInt64:
        self.inner.advance_ns(self.step_ns)
        return self.inner.now_ns()


def _handshake(mut stand: StandIn, lease: String) raises HandshakeError -> Supervised:
    """The handshake of the stand-in with the production ready word and limit,
    on a clock that does not move."""
    return Supervised.handshake(stand.child, stand.out, lease, READY, READY_WAIT_MS, ManualClock())


def _failure(script: String, lease: String, limit_ms: Int) raises -> String:
    """The text of the refusal of the stand-in running `script`, which must be
    refused; the stand-in is then gone (reaped), whatever it was doing."""
    var stand = _start(script)
    var pid = stand.pid()
    var text = String()
    try:
        _ = Supervised.handshake(stand.child, stand.out, lease, READY, limit_ms, ManualClock())
        text = "the handshake passed"
    except e:
        text = String(e)
    assert_false(Bool(process_identity(pid)), "the child that could not say is left behind")
    stand.done = True
    stand.finish()
    return text


def test_a_run_has_no_end_until_its_record_is_there() raises:
    """While the supervisor runs without a record there is no end, no tail and
    no time, and `run_end` says so; with the record there (the supervisor still
    running, as it is for a moment after it writes it) the end, tail and time
    are the record's, and a `wait` that was waiting returns, looking every poll
    interval."""
    var lease = _scratch()
    var stand = _start(_HOLDS)
    var run = _handshake(stand, lease)
    assert_true(run.id().alive())
    assert_equal(run.id().pid, UInt32(stand.pid()))
    assert_equal(run.lease(), lease)
    assert_false(Bool(run.try_end()))
    assert_true(run.run_end() == RunEnd.Failed("the run has not ended"))
    assert_true(run.tail() == LogTail())
    assert_false(Bool(run.finished_ms()))

    var sleeper = ReleasingSleeper(lease, stand.hold, 3)
    stand.hold = -1
    run.wait(sleeper)
    var poll = Int64(SUPERVISED_POLL_MS)
    var expected: List[Int64] = [poll, poll, poll]
    assert_true(sleeper.slept == expected)
    var again = RecordingSleeper()
    run.wait(again)
    assert_equal(len(again.slept), 0)
    assert_true(run.try_end().value() == RunEnd.Exited(7))
    assert_true(run.run_end() == RunEnd.Exited(7))
    assert_true(run.tail() == _a_record().tail)
    assert_equal(run.finished_ms().value(), UInt64(1234))
    _ = stand.wait()
    stand.finish()
    _remove_tree(lease)
    print("  test_a_run_has_no_end_until_its_record_is_there: PASS")


def test_a_supervisor_that_is_gone_without_a_record_failed_the_run() raises:
    """A supervisor that died without a record is not taken for a run still
    going, and a wait for it ends: the run failed, with the reason, and has no
    tail or time."""
    var lease = _scratch()
    var stand = _start(_SAYS_READY)
    var run = _handshake(stand, lease)
    var sleeper = RecordingSleeper()
    run.wait(sleeper)
    stand.done = True  # `try_end` collected the supervisor, which is its job
    assert_true(run.try_end().value() == RunEnd.Failed(GONE))
    assert_true(run.tail() == LogTail())
    assert_false(Bool(run.finished_ms()))
    stand.finish()
    _remove_tree(lease)
    print("  test_a_supervisor_that_is_gone_without_a_record_failed_the_run: PASS")


def test_forcing_a_run_ends_its_supervisor_and_waits_for_it() raises:
    """A forced end that leaves the supervisor running or does not wait for it
    is caught: the supervisor held on its stdin is killed, and the run has then
    failed."""
    var lease = _scratch()
    var stand = _start(_HOLDS)
    var run = _handshake(stand, lease)
    var sleeper = RecordingSleeper()
    run.force(sleeper)
    stand.done = True
    assert_false(run.id().alive())
    assert_true(run.try_end().value() == RunEnd.Failed(GONE))
    stand.finish()
    _remove_tree(lease)
    print("  test_forcing_a_run_ends_its_supervisor_and_waits_for_it: PASS")


def test_forcing_a_run_whose_record_is_written_leaves_the_supervisor_to_exit() raises:
    """A supervisor that wrote its exit record is not killed by a forced end,
    which then returns at once with the record's end."""
    var lease = _scratch()
    var stand = _start(_HOLDS)
    var run = _handshake(stand, lease)
    write_record(lease, _a_record())
    var sleeper = RecordingSleeper()
    run.force(sleeper)
    assert_equal(len(sleeper.slept), 0)
    assert_true(run.id().alive())
    assert_true(run.run_end() == RunEnd.Exited(7))
    stand.release()
    var info = stand.wait()
    assert_equal(Int(info.exit_code), 1)  # `read` at the end of its input
    stand.finish()
    _remove_tree(lease)
    print("  test_forcing_a_run_whose_record_is_written_leaves_the_supervisor_to_exit: PASS")


def test_a_record_that_cannot_be_read_ends_the_run_in_failure() raises:
    """A record that cannot be read is not taken for no record or for a good
    one: the run has ended, as a failure saying the record cannot be read, and
    has no tail or time."""
    var lease = _scratch()
    with open(exit_record_path(lease), "w") as f:
        f.write("{")
    var stand = _start(_SAYS_READY)
    var run = _handshake(stand, lease)
    var sleeper = RecordingSleeper()
    run.wait(sleeper)
    stand.done = True
    var end = run.try_end().value().copy()
    assert_true(end.is_failed())
    var prefix = "the exit record cannot be read: " + exit_record_path(lease) + ": not JSON: JsonError:"
    assert_true(end.why.startswith(prefix), end.why)
    assert_true(run.tail() == LogTail())
    assert_false(Bool(run.finished_ms()))
    stand.finish()
    _remove_tree(lease)
    print("  test_a_record_that_cannot_be_read_ends_the_run_in_failure: PASS")


def test_a_supervisor_that_does_not_say_it_is_ready_fails_the_start() raises:
    """A start does not succeed without the supervisor's word: a child that says
    something else, says too little and ends, or says nothing and ends is an
    error each, and the child that could not say is not left behind; one that
    cannot be run is refused by the launch."""
    var lease = _scratch()
    assert_equal(
        _failure("printf 'wrong-word!!'", lease, READY_WAIT_MS),
        "the supervisor said something other than its ready word",
    )
    assert_equal(
        _failure("printf 'sup'", lease, READY_WAIT_MS),
        "the supervisor did not say it is ready: the output ended before the whole word",
    )
    assert_equal(
        _failure("exit 0", lease, READY_WAIT_MS),
        "the supervisor did not say it is ready: the output ended before the whole word",
    )
    var input_read = Int32(-1)
    var input_write = Int32(-1)
    assert_equal(Int(proc_pipe(input_read, input_write)), 0)
    var missing = LaunchedChild()
    var pid = missing.spawn(
        ChildSpec(lease + "/no-such-program"), Launch(ChildStdio(input_read, input_write, input_write))
    )
    proc_close(input_read)
    proc_close(input_write)
    assert_equal(Int(pid), -2)  # -ENOENT
    _remove_tree(lease)
    print("  test_a_supervisor_that_does_not_say_it_is_ready_fails_the_start: PASS")


def test_a_supervisor_silent_past_the_limit_is_killed_and_the_start_fails() raises:
    """A supervisor stuck before its ready word does not block the start for
    good: with no time allowed, a child that never answers fails the start
    naming the limit, and the child is killed and reaped."""
    var lease = _scratch()
    assert_equal(
        _failure("read nothing", lease, 0),
        "the supervisor did not say it is ready within 0ns",
    )
    _remove_tree(lease)
    print("  test_a_supervisor_silent_past_the_limit_is_killed_and_the_start_fails: PASS")


def test_a_word_that_comes_in_pieces_is_read_whole() raises:
    """A ready word that arrives in two writes passes the handshake, which
    names the child's identity and the lease."""
    var lease = _scratch()
    var stand = _start("printf 'super'; printf 'vising\\n'; read nothing")
    var run = _handshake(stand, lease)
    var named = process_identity(stand.pid()).value()
    assert_equal(run.id().pid, UInt32(stand.pid()))
    assert_equal(run.id().start, named.start)
    assert_equal(run.lease(), lease)
    stand.finish()
    _remove_tree(lease)
    print("  test_a_word_that_comes_in_pieces_is_read_whole: PASS")


def test_a_deadline_that_passes_between_two_pieces_of_the_word_ends_the_wait() raises:
    """The limit is for the whole word: a child that says a part of it and then
    nothing is silent once the deadline passes between the reads, whatever it
    said, and is killed and reaped."""
    var lease = _scratch()
    var stand = _start("printf 'sup'; read nothing")
    var pid = stand.pid()
    var text = String()
    try:
        # The clock is read for the deadline (60 s on, 100 s from it), before the
        # first wait (120 s: 40 s left) and before the second (180 s: past).
        _ = Supervised.handshake(
            stand.child, stand.out, lease, READY, 100_000, AdvancingClock(60_000_000_000)
        )
    except e:
        text = String(e)
    assert_equal(text, "the supervisor did not say it is ready within 100s")
    assert_false(Bool(process_identity(pid)))
    stand.done = True
    stand.finish()
    _remove_tree(lease)
    print("  test_a_deadline_that_passes_between_two_pieces_of_the_word_ends_the_wait: PASS")


def test_a_child_that_ended_before_it_was_named_cannot_be_named() raises:
    """A child that has ended and been collected has no start time to name, so
    the handshake refuses it as unnamed, after the pid it was started with."""
    var stand = _start("exit 0")
    var pid = stand.pid()
    _ = stand.wait()
    var text = String()
    try:
        _ = Supervised.handshake(stand.child, stand.out, "/lease", READY, READY_WAIT_MS, ManualClock())
    except e:
        text = String(e)
    assert_equal(text, "the start time of the supervisor cannot be read")
    assert_true(pid > 0)
    stand.finish()
    print("  test_a_child_that_ended_before_it_was_named_cannot_be_named: PASS")


def test_a_descriptor_that_cannot_be_read_fails_the_start() raises:
    """A descriptor that is not open fails the handshake with the errno the
    wait or the read gave, and the child is killed and reaped."""
    var stand = _start("read nothing")
    var pid = stand.pid()
    var text = String()
    try:
        _ = Supervised.handshake(stand.child, Int32(987654), "/lease", READY, READY_WAIT_MS, ManualClock())
    except e:
        text = String(e)
    assert_equal(text, "the supervisor did not say it is ready: reading the word failed: errno 9")
    assert_false(Bool(process_identity(pid)))
    stand.done = True
    stand.finish()
    print("  test_a_descriptor_that_cannot_be_read_fails_the_start: PASS")


def test_a_child_that_was_never_started_cannot_be_named() raises:
    """A child with no pid has no start time, so the handshake refuses it as
    unnamed and signals nothing."""
    var child = LaunchedChild()
    var text = String()
    try:
        _ = Supervised.handshake(child, Int32(-1), "/lease", READY, READY_WAIT_MS, ManualClock())
    except e:
        text = String(e)
    assert_equal(text, "the start time of the supervisor cannot be read")
    print("  test_a_child_that_was_never_started_cannot_be_named: PASS")


def test_an_adopted_run_reads_the_record_of_the_lease_it_was_given() raises:
    """An adopted run is the handle of the supervisor and lease it was given,
    and it starts nothing: a supervisor that is gone with no record is a failed
    run."""
    var lease = _scratch()
    var gone = SupervisorId(UInt32.MAX, 0)
    var run = Supervised.adopt(lease, gone)
    assert_true(run.id() == gone)
    assert_equal(run.lease(), lease)
    assert_true(run.try_end().value() == RunEnd.Failed(GONE))
    write_record(lease, _a_record())
    assert_true(run.try_end().value() == RunEnd.Exited(7))
    assert_equal(
        String(run), "Supervised(" + String(UInt32.MAX) + "@0, " + lease + ")"
    )
    _remove_tree(lease)
    print("  test_an_adopted_run_reads_the_record_of_the_lease_it_was_given: PASS")


def test_each_failed_handshake_says_why_in_full() raises:
    """The whole text of each way a handshake fails, which is what a start
    reports; a limit is written as Rust writes a duration."""
    assert_equal(String(HandshakeError.Unnamed()), "the start time of the supervisor cannot be read")
    assert_equal(
        String(HandshakeError.Silent(30_000)), "the supervisor did not say it is ready within 30s"
    )
    assert_equal(
        String(HandshakeError.Unread("closed early")), "the supervisor did not say it is ready: closed early"
    )
    assert_equal(
        String(HandshakeError.WrongWord()), "the supervisor said something other than its ready word"
    )
    assert_true(HandshakeError.Silent(5) == HandshakeError.Silent(5))
    assert_false(HandshakeError.Silent(5) == HandshakeError.Silent(6))
    assert_false(HandshakeError.Unread("a") == HandshakeError.Unread("b"))
    assert_false(HandshakeError.Unnamed() == HandshakeError.WrongWord())
    assert_equal(duration_text(0), "0ns")
    assert_equal(duration_text(-5), "0ns")
    assert_equal(duration_text(1), "1ms")
    assert_equal(duration_text(500), "500ms")
    assert_equal(duration_text(999), "999ms")
    assert_equal(duration_text(1000), "1s")
    assert_equal(duration_text(1500), "1.5s")
    assert_equal(duration_text(1001), "1.001s")
    assert_equal(duration_text(1010), "1.01s")
    assert_equal(duration_text(61_000), "61s")
    assert_equal(duration_text(READY_WAIT_MS), "30s")
    print("  test_each_failed_handshake_says_why_in_full: PASS")


def test_looking_at_a_run_whose_supervisor_ended_collects_the_supervisor() raises:
    """The handle collects the supervisor it finds ended when it looks at the
    run: a zombie child of this process has no entry after `try_end`. A zombie
    is only seen on Linux; on macOS the process table has no answer for one."""
    comptime if CompilationTarget.is_linux():
        var lease = _scratch()
        var stand = _start("exit 0")
        var id = SupervisorId.of(UInt32(stand.pid())).value()
        while id.alive():  # until it has ended: a zombie is not alive
            pass
        var run = Supervised.adopt(lease, id)
        assert_true(run.try_end().value() == RunEnd.Failed(GONE))
        assert_false(Bool(process_identity(stand.pid())))
        stand.done = True
        stand.finish()
        _remove_tree(lease)
    else:
        print("  (macOS: proc_pidinfo gives no answer for a zombie, so there is nothing to collect; not run)")
    print("  test_looking_at_a_run_whose_supervisor_ended_collects_the_supervisor: PASS")


def main() raises:
    test_a_run_has_no_end_until_its_record_is_there()
    test_a_supervisor_that_is_gone_without_a_record_failed_the_run()
    test_forcing_a_run_ends_its_supervisor_and_waits_for_it()
    test_forcing_a_run_whose_record_is_written_leaves_the_supervisor_to_exit()
    test_a_record_that_cannot_be_read_ends_the_run_in_failure()
    test_a_supervisor_that_does_not_say_it_is_ready_fails_the_start()
    test_a_supervisor_silent_past_the_limit_is_killed_and_the_start_fails()
    test_a_word_that_comes_in_pieces_is_read_whole()
    test_a_deadline_that_passes_between_two_pieces_of_the_word_ends_the_wait()
    test_a_child_that_ended_before_it_was_named_cannot_be_named()
    test_a_descriptor_that_cannot_be_read_fails_the_start()
    test_a_child_that_was_never_started_cannot_be_named()
    test_an_adopted_run_reads_the_record_of_the_lease_it_was_given()
    test_each_failed_handshake_says_why_in_full()
    test_looking_at_a_run_whose_supervisor_ended_collects_the_supervisor()
    print("test_supervised: PASS")
