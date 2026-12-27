# =============================================================================
# test_identity.mojo: the identity of a supervisor process, the file that names
# a lease's supervisor, and the end of a supervisor by force.
#
# Ports these tests of crates/js-supervise/src/tests.rs, in their order:
#   only_the_process_that_started_then_and_still_runs_is_alive,
#   ending_a_supervisor_kills_its_group_and_only_when_it_is_the_same_process,
#   a_supervisor_that_wrote_its_exit_record_is_left_to_exit,
#   an_exit_record_that_cannot_be_read_does_not_spare_the_supervisor,
#   a_lease_names_its_supervisor_in_a_file_of_its_own,
#   a_supervisor_is_known_by_the_lease_its_command_line_names,
#   a_process_runs_as_its_own_user_and_no_other,
#   an_ended_supervisor_not_yet_collected_is_not_alive,
#   an_ended_supervisor_that_nothing_waits_for_is_collected and
#   a_process_that_is_not_the_ended_supervisor_is_not_collected.
# (`looking_at_a_run_whose_supervisor_ended_collects_the_supervisor` is in
# test_supervised.mojo, with the handle it is about.)
#
# Not ported, because komira owns what they test: the_state_and_start_time_are_
# fields_3_and_22_of_a_stat_line (komira's `process_identity` reads the stat
# line) and a_macos_process_status_is_read_as_the_letter_ps_shows (the macOS
# process table is read by komira's `process_identity`).
#
# Differences from the Rust tests: a stand-in supervisor is `/bin/sh` started
# with komira's `LaunchedChild` on pipes of the test's (stdin a pipe the test
# holds the write end of, so closing it releases the child; stdout a pipe the
# test reads), where Rust holds it on a fifo; this process's pid is what a child
# shell prints as `$PPID`, since this repository makes no call of its own. The
# tests that call a macOS-only function run it on macOS and, elsewhere, assert
# the refusal the call gives (ENOSYS); the ones that read `/proc` say why they
# do not run on macOS.
# =============================================================================

from std.os import listdir, mkdir, remove, rmdir, symlink
from std.os.path import isdir, islink, realpath
from std.sys.info import CompilationTarget
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from libc.process_calls import geteuid
from libc.sys_error import Errno
from supervisor import ChildSpec, ChildStdio, ExitInfo, Launch, LaunchedChild, SIGKILL, process_identity
from supervisor.proc_ffi import (
    proc_close,
    proc_pipe,
    proc_read,
)

from js_supervise import (
    ExitRecord,
    IdentityError,
    LogTail,
    RunEnd,
    SupervisorId,
    darwin_runs_as,
    end_supervisor,
    exit_record_path,
    no_argument_area,
    note_supervisor,
    parse_unsigned,
    recorded_supervisor,
    supervisor_path,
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
    return ExitRecord(RunEnd.Exited(7), LogTail(), UInt64(1234))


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


def _read_exactly(fd: Int32, count: Int) raises -> String:
    """The next `count` bytes of the descriptor, waiting for them."""
    var got = List[UInt8]()
    var chunk = List[UInt8](length=count, fill=UInt8(0))
    while len(got) < count:
        var n = proc_read(fd, chunk, count - len(got))
        if n <= 0:
            raise Error("the stand-in's output ended")
        got.extend(Span(chunk)[0:n])
    return String(unsafe_from_utf8=Span(got))


def _own_pid() raises -> UInt32:
    """This process's id: what a shell child of it prints as its parent."""
    var shell = _start("echo $PPID")
    var text = String()
    var chunk = List[UInt8](length=64, fill=UInt8(0))
    var got = List[UInt8]()
    while True:
        var n = proc_read(shell.out, chunk, 64)
        if n <= 0:
            break
        got.extend(Span(chunk)[0:n])
    shell.finish()
    text = String(unsafe_from_utf8=Span(got))
    var digits = text.strip()
    var parsed = parse_unsigned(Span(digits.as_bytes()), UInt64(UInt32.MAX))
    if not parsed:
        raise Error("no pid in " + text)
    return UInt32(parsed.value())


def _me() raises -> SupervisorId:
    var found = SupervisorId.of(_own_pid())
    if not found:
        raise Error("this process has no entry in the process table")
    return found.value()


def _gone() -> SupervisorId:
    """An identity of no process: a pid no table holds."""
    return SupervisorId(UInt32.MAX, 0)


def test_only_the_process_that_started_then_and_still_runs_is_alive() raises:
    """Only the same pid with the same start time that is not a zombie is
    alive; a pid that is gone, a reused pid (another start time), a pid that is
    no process id and a process that ended are not."""
    var me = _me()
    assert_true(me.alive())
    assert_false(SupervisorId(me.pid, me.start + 1).alive())
    assert_false(Bool(SupervisorId.of(UInt32.MAX)))
    assert_false(Bool(SupervisorId.of(0)))
    assert_false(Bool(SupervisorId.of(UInt32(Int32.MAX) + 1)))
    assert_false(SupervisorId(UInt32.MAX, me.start).alive())
    assert_false(SupervisorId(0, me.start).alive())
    assert_false(SupervisorId(UInt32(Int32.MAX) + 1, me.start).alive())
    var shell = _start("exit 0")
    var id = SupervisorId.of(UInt32(shell.pid()))
    assert_true(Bool(id))
    _ = shell.wait()
    assert_false(id.value().alive())
    shell.finish()
    assert_equal(String(me), String(me.pid) + "@" + String(me.start))
    assert_true(me == SupervisorId(me.pid, me.start))
    assert_false(me == SupervisorId(me.pid, me.start + 1))
    assert_false(me == SupervisorId(me.pid + 1, me.start))
    print("  test_only_the_process_that_started_then_and_still_runs_is_alive: PASS")


def test_ending_a_supervisor_kills_its_group_and_only_when_it_is_the_same_process() raises:
    """A live supervisor's whole group is sent `SIGKILL`; a gone id, a reused
    pid (another start time) and a pid that is no pid signal nothing (this test
    would die with the group of its own pid otherwise)."""
    var lease = _scratch()
    var me = _me()
    end_supervisor(SupervisorId(me.pid, me.start + 1), lease)
    end_supervisor(SupervisorId(0, me.start), lease)
    end_supervisor(_gone(), lease)
    end_supervisor(SupervisorId(UInt32(Int32.MAX) + 1, me.start), lease)

    var stand = _start("read nothing")
    var id = SupervisorId.of(UInt32(stand.pid())).value()
    assert_true(id.alive())
    end_supervisor(id, lease)
    var info = stand.wait()
    assert_equal(Int(info.signal), 9)
    assert_false(id.alive())
    end_supervisor(id, lease)
    stand.finish()
    _remove_tree(lease)
    print("  test_ending_a_supervisor_kills_its_group_and_only_when_it_is_the_same_process: PASS")


def test_a_supervisor_that_wrote_its_exit_record_is_left_to_exit() raises:
    """Once the lease holds the exit record the supervisor is only exiting (in
    a coverage build, writing the profile a kill would cut short), so the live
    process is not signalled and exits by itself; the next call, once it is
    gone, signals nothing either."""
    var lease = _scratch()
    write_record(lease, _a_record())
    var stand = _start("read nothing")
    var id = SupervisorId.of(UInt32(stand.pid())).value()
    end_supervisor(id, lease)
    assert_true(id.alive(), "signalled although its record is written")
    stand.release()
    var info = stand.wait()
    assert_equal(Int(info.exit_code), 1)  # `read` at the end of its input
    assert_equal(Int(info.signal), -1)
    end_supervisor(id, lease)
    stand.finish()
    _remove_tree(lease)
    print("  test_a_supervisor_that_wrote_its_exit_record_is_left_to_exit: PASS")


def test_an_exit_record_that_cannot_be_read_does_not_spare_the_supervisor() raises:
    """An `exit.json` that is a directory, a link to a good record, or text
    that is not a record is not a record the reader accepts, so the live
    supervisor is ended as one with no record."""
    var good = _scratch()
    write_record(good, _a_record())
    var as_dir = _scratch()
    mkdir(exit_record_path(as_dir))
    var as_link = _scratch()
    symlink(exit_record_path(good), exit_record_path(as_link))
    var as_text = _scratch()
    with open(exit_record_path(as_text), "w") as f:
        f.write("{")
    var leases = List[String]()
    leases.append(as_dir)
    leases.append(as_link)
    leases.append(as_text)
    for lease in leases:
        var stand = _start("read nothing")
        var id = SupervisorId.of(UInt32(stand.pid())).value()
        end_supervisor(id, lease)
        var info = stand.wait()
        assert_equal(Int(info.signal), 9, lease)
        stand.finish()
    _remove_tree(good)
    _remove_tree(as_dir)
    _remove_tree(as_link)
    _remove_tree(as_text)
    print("  test_an_exit_record_that_cannot_be_read_does_not_spare_the_supervisor: PASS")


def _recorded_as(lease: String, text: String) raises -> Optional[SupervisorId]:
    """What `recorded_supervisor` makes of the supervisor file holding `text`."""
    with open(supervisor_path(lease), "w") as f:
        f.write(text)
    return recorded_supervisor(lease)


def test_a_lease_names_its_supervisor_in_a_file_of_its_own() raises:
    """What `note_supervisor` wrote is read back (over what was there); a file
    that does not hold a pid and a start time, a link and a directory name none;
    only the first 64 bytes are read."""
    var dir = _scratch()
    var lease = dir + "/lease"
    mkdir(lease)
    var path = supervisor_path(lease)
    assert_false(Bool(recorded_supervisor(lease)))
    var me = _me()
    note_supervisor(lease, me)
    assert_true(recorded_supervisor(lease).value() == me)
    var other = SupervisorId(1, 2)
    note_supervisor(lease, other)
    assert_true(recorded_supervisor(lease).value() == other)
    with open(path, "r") as f:
        assert_equal(f.read(), "1 2\n")

    var junk = List[String]()
    junk.append("")
    junk.append("12")
    junk.append("x 1")
    junk.append("1 y")
    junk.append("-3 4")
    junk.append("3 -4")
    junk.append("+ 4")
    junk.append("4294967296 1")
    junk.append("1 18446744073709551616")
    junk.append("1.5 2")
    junk.append(" \n\t ")
    for text in junk:
        assert_false(Bool(_recorded_as(lease, text)), text)
    assert_true(_recorded_as(lease, "3 4 and more words").value() == SupervisorId(3, 4))
    assert_true(_recorded_as(lease, "  +5\t+6\r\n").value() == SupervisorId(5, 6))
    assert_true(_recorded_as(lease, "4294967295 18446744073709551615").value() == SupervisorId(UInt32.MAX, UInt64.MAX))
    assert_true(_recorded_as(lease, "0 0").value() == SupervisorId(0, 0))
    assert_true(_recorded_as(lease, "7 8" + String(" ") * 70 + "junk").value() == SupervisorId(7, 8))
    assert_false(Bool(_recorded_as(lease, String(" ") * 64 + "7 8")))
    assert_false(Bool(_recorded_as(lease, "7 8 " + String(" ") * 59 + chr(0xE9))))
    _write_with_last_byte(path, "7 8 ", 0xFF)
    assert_false(Bool(recorded_supervisor(lease)))

    remove(path)
    var target = dir + "/target"
    with open(target, "w") as f:
        f.write("3 4")
    symlink(target, path)
    assert_false(Bool(recorded_supervisor(lease)))
    note_supervisor(lease, other)
    assert_false(islink(path))
    assert_true(recorded_supervisor(lease).value() == other)
    with open(target, "r") as f:
        assert_equal(f.read(), "3 4")
    remove(path)
    mkdir(path)
    assert_false(Bool(recorded_supervisor(lease)))
    note_supervisor(lease, other)
    assert_false(Bool(recorded_supervisor(lease)))
    note_supervisor(dir + "/no-such-lease", other)
    _remove_tree(dir)
    print("  test_a_lease_names_its_supervisor_in_a_file_of_its_own: PASS")


def _write_with_last_byte(path: String, text: String, last: UInt8) raises:
    """Writes `text` and then the byte `last` to `path`."""
    var bytes = _bytes(text)
    bytes.append(last)
    with open(path, "w") as f:
        f.write_bytes(Span(bytes))


def test_a_number_is_decimal_digits_that_fit() raises:
    """A number is digits with an optional `+`, not above its limit, and
    nothing else."""
    assert_equal(parse_unsigned(Span(_bytes("0")), 10).value(), 0)
    assert_equal(parse_unsigned(Span(_bytes("+10")), 10).value(), 10)
    assert_equal(parse_unsigned(Span(_bytes("10")), 10).value(), 10)
    assert_false(Bool(parse_unsigned(Span(_bytes("11")), 10)))
    assert_false(Bool(parse_unsigned(Span(_bytes("")), 10)))
    assert_false(Bool(parse_unsigned(Span(_bytes("+")), 10)))
    assert_false(Bool(parse_unsigned(Span(_bytes("1x")), 10)))
    assert_false(Bool(parse_unsigned(Span(_bytes("-1")), 10)))
    assert_false(Bool(parse_unsigned(Span(_bytes("100")), 99)))
    assert_equal(parse_unsigned(Span(_bytes("99")), 99).value(), 99)
    assert_equal(parse_unsigned(Span(_bytes("18446744073709551615")), UInt64.MAX).value(), UInt64.MAX)
    assert_false(Bool(parse_unsigned(Span(_bytes("18446744073709551616")), UInt64.MAX)))
    assert_false(Bool(parse_unsigned(Span(_bytes("99999999999999999999")), UInt64.MAX)))
    print("  test_a_number_is_decimal_digits_that_fit: PASS")


def test_a_supervisor_is_known_by_the_lease_its_command_line_names() raises:
    """A process whose command line names the lease where the supervisor's
    names it is that lease's, and is not another lease's; this process (whose
    command line names no lease) and a process that is gone supervise none. On
    macOS the question is refused, since komira cannot read a command line."""
    var dir = _scratch()
    var lease = dir + "/lease"
    mkdir(lease)
    # `/bin/sh -c <script> <lease>`: the command line is `/bin/sh -c <script>
    # <lease>`, the lease fourth. Right after the spawn the kernel may not have
    # set the new program's arguments yet: the shell's word says it runs, and
    # its command line is set by then.
    var stand = _start("echo up; read line", lease)
    assert_equal(_read_exactly(stand.out, 3), "up\n")
    var id = SupervisorId.of(UInt32(stand.pid())).value()
    var me = _me()
    comptime if CompilationTarget.is_macos():
        var refused = False
        try:
            _ = id.supervises(lease)
        except e:
            refused = e == no_argument_area(id.pid)
        assert_true(refused)
        print("  (macOS: the answer is the refusal; the Linux half of this test does not run)")
    else:
        assert_true(id.supervises(lease))
        assert_false(id.supervises(dir + "/another-lease"))
        assert_false(me.supervises(lease))
        assert_false(_gone().supervises(lease))
        stand.release()
        _ = stand.wait()
        assert_false(id.supervises(lease))
    stand.finish()
    _remove_tree(dir)
    print("  test_a_supervisor_is_known_by_the_lease_its_command_line_names: PASS")


def test_a_process_runs_as_its_own_user_and_no_other() raises:
    """This process runs as its own user and as no other, and a pid that is
    gone runs as nobody. It catches a teardown that would signal a process of
    another user."""
    var me = _me()
    var uid = geteuid()
    assert_true(me.runs_as(uid))
    assert_false(me.runs_as(uid + 1))
    assert_false(_gone().runs_as(uid))
    assert_false(SupervisorId(UInt32(Int32.MAX), me.start).runs_as(uid))  # a pid no process has
    assert_false(SupervisorId(0, me.start).runs_as(uid))
    assert_false(SupervisorId(UInt32(Int32.MAX) + 1, me.start).runs_as(uid))
    print("  test_a_process_runs_as_its_own_user_and_no_other: PASS")


def test_the_effective_user_is_read_by_macos_sys_on_macos_alone() raises:
    """On macOS the user of a process is its effective user, read by
    `macos_sys`; anywhere else that call is refused `ENOSYS`, by name."""
    var me = _me()
    comptime if CompilationTarget.is_macos():
        assert_true(darwin_runs_as(me.pid, geteuid()))
        assert_false(darwin_runs_as(me.pid, geteuid() + 1))
        assert_false(darwin_runs_as(UInt32.MAX - 1, geteuid()))
    else:
        var refused = False
        try:
            _ = darwin_runs_as(me.pid, geteuid())
        except e:
            refused = e.errno == Errno.ENOSYS
        assert_true(refused)
    print("  test_the_effective_user_is_read_by_macos_sys_on_macos_alone: PASS")


def _await_zombie(pid: Int32) raises:
    """Waits until the child `pid` has ended and is not yet collected: its
    identity, taken at once, is not alive any more (a zombie is not alive). The
    wait is for that event, and ends with it."""
    var id = SupervisorId.of(UInt32(pid))
    if not id:
        return
    while id.value().alive():
        pass


def test_an_ended_supervisor_not_yet_collected_is_not_alive() raises:
    """A supervisor that has ended and is not collected (a zombie) is not
    alive, though its identity was taken while it ran: on Linux the process
    table still shows it, macOS gives no answer for a zombie. Once it is
    collected, no process has its pid."""
    var stand = _start("read nothing")
    var id = SupervisorId.of(UInt32(stand.pid())).value()
    assert_true(id.alive())
    stand.release()
    _await_zombie(stand.pid())
    assert_false(id.alive())
    var entry = process_identity(stand.pid())
    comptime if CompilationTarget.is_linux():
        assert_true(Bool(entry))
        assert_equal(entry.value().start, id.start)
    else:
        assert_false(Bool(entry))
    _ = stand.wait()
    assert_false(Bool(SupervisorId.of(id.pid)))
    stand.finish()
    print("  test_an_ended_supervisor_not_yet_collected_is_not_alive: PASS")


def _ended_not_collected() raises -> StandIn:
    """A child of this process that has ended and is not collected."""
    var stand = _start("exit 0")
    _await_zombie(stand.pid())
    return stand^


def test_an_ended_supervisor_that_nothing_waits_for_is_collected() raises:
    """An ended process of this one's own that nothing waits for is collected:
    it is a zombie (not alive) before the call and has no entry after it. It
    catches an adopted supervisor that stays a zombie until the next restart.
    A zombie is only seen on Linux; on macOS the call collects nothing."""
    comptime if CompilationTarget.is_linux():
        var stand = _ended_not_collected()
        var id = SupervisorId.of(UInt32(stand.pid())).value()
        assert_false(id.alive())
        assert_true(Bool(process_identity(Int32(id.pid))))
        id.reap()
        assert_false(Bool(process_identity(Int32(id.pid))))
        stand.done = True
        stand.finish()
    else:
        print("  (macOS: proc_pidinfo gives no answer for a zombie, so reap collects nothing; not run)")
    print("  test_an_ended_supervisor_that_nothing_waits_for_is_collected: PASS")


def test_a_process_that_is_not_the_ended_supervisor_is_not_collected() raises:
    """A zombie of another start time (a reused pid) and a pid that is no
    process id are left alone: the zombie stays until its own identity collects
    it. It catches a collect that takes the status of a process that is not the
    supervisor."""
    comptime if CompilationTarget.is_linux():
        var stand = _ended_not_collected()
        var id = SupervisorId.of(UInt32(stand.pid())).value()
        SupervisorId(id.pid, id.start + 1).reap()
        assert_true(Bool(process_identity(Int32(id.pid))))
        _gone().reap()
        SupervisorId(0, 0).reap()
        SupervisorId(UInt32(Int32.MAX) + 1, 0).reap()
        id.reap()
        assert_false(Bool(process_identity(Int32(id.pid))))
        stand.done = True
        stand.finish()
    else:
        print("  (macOS: proc_pidinfo gives no answer for a zombie, so reap collects nothing; not run)")
    print("  test_a_process_that_is_not_the_ended_supervisor_is_not_collected: PASS")


def test_a_live_process_and_one_that_is_not_a_child_are_not_collected() raises:
    """`reap` of a process that runs does nothing, and of this process's own
    entry (not a zombie) does nothing."""
    var stand = _start("read nothing")
    var id = SupervisorId.of(UInt32(stand.pid())).value()
    id.reap()
    assert_true(id.alive())
    stand.finish()
    var me = _me()
    me.reap()
    assert_true(me.alive())
    print("  test_a_live_process_and_one_that_is_not_a_child_are_not_collected: PASS")


def main() raises:
    test_only_the_process_that_started_then_and_still_runs_is_alive()
    test_ending_a_supervisor_kills_its_group_and_only_when_it_is_the_same_process()
    test_a_supervisor_that_wrote_its_exit_record_is_left_to_exit()
    test_an_exit_record_that_cannot_be_read_does_not_spare_the_supervisor()
    test_a_lease_names_its_supervisor_in_a_file_of_its_own()
    test_a_number_is_decimal_digits_that_fit()
    test_a_supervisor_is_known_by_the_lease_its_command_line_names()
    test_a_process_runs_as_its_own_user_and_no_other()
    test_the_effective_user_is_read_by_macos_sys_on_macos_alone()
    test_an_ended_supervisor_not_yet_collected_is_not_alive()
    test_an_ended_supervisor_that_nothing_waits_for_is_collected()
    test_a_process_that_is_not_the_ended_supervisor_is_not_collected()
    test_a_live_process_and_one_that_is_not_a_child_are_not_collected()
    print("test_identity: PASS")
