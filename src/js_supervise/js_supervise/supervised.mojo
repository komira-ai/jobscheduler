# =============================================================================
# supervised.mojo: the handle on a supervised run: the handshake that starts
# it, `end_supervisor`, and `Supervised`, which reads how the run ended.
#
# The port of `Supervised`, `HandshakeError`, `answer`, `give_up` and
# `end_supervisor` of `crates/js-supervise/src/lib.rs`. What differs, and why:
#
# - The child is a komira `LaunchedChild` (the caller started it with its
#   standard output the write end of a pipe and in a process group of its own,
#   `Launch.set_new_session`), and `from_child` is the read end of that pipe as
#   a descriptor the caller keeps owning. The handshake starts no thread: it
#   waits for the word on the descriptor (`poll`, then `read`), so that a child
#   silent for `limit_ms` ends the wait. Rust's thread that waits for the child
#   so it never stays a zombie is not made: the zombie is collected by
#   `SupervisorId.reap`, which every `try_end` of a handle runs once the
#   supervisor is gone.
# - Time is injected. The handshake reads the deadline from a komira `Clock`
#   (`MonotonicClock` in a program, a manual clock in a test), and `wait` and
#   `force` wait through a komira `Sleeper`, so that a test moves no real time
#   (Rust's are `async` and sleep on `tokio`). A limit is a count of
#   milliseconds.
# - The text of a `HandshakeError` is the Rust one; `Silent` writes the limit
#   as Rust's `Duration` does (`30s`, `1.5s`, `500ms`, `0ns`).
# =============================================================================

from clock import Clock
from libc.process_calls import Signal, kill_group
from retry import Sleeper
from supervisor import LaunchedChild, SIGKILL
from supervisor.proc_ffi import proc_read, proc_wait_readable

from ._fdio import bytes_of
from .exit_file import read_exit_record
from .identity import SupervisorId, _process_id
from .record import (
    ExitRecord,
    GONE,
    LogTail,
    RunEnd,
    SUPERVISED_POLL_MS,
)


def duration_text(ms: Int) -> String:
    """`ms` milliseconds as Rust's `Debug` writes a `Duration`: `0ns` for none,
    `500ms` under a second, else seconds with the fraction that is not zero
    (`30s`, `1.5s`, `1.001s`)."""
    if ms <= 0:
        return "0ns"
    if ms < 1000:
        return String(ms) + "ms"
    var fraction = ms % 1000
    if fraction == 0:
        return String(ms // 1000) + "s"
    var digits = String(fraction)
    while digits.byte_length() < 3:
        var joined = "0" + digits
        digits = joined^
    var keep = digits.byte_length()
    while keep > 0 and digits.as_bytes()[keep - 1] == 48:
        keep -= 1
    var trimmed = String(digits[byte=0:keep])
    digits = trimmed^
    return String(ms // 1000) + "." + digits + "s"


struct HandshakeError(Copyable, Equatable, Movable, Writable):
    """Why a supervisor did not pass its handshake (`Supervised.handshake`):
    `Unnamed`, the process table has no start time for the child, so it cannot
    be named; `Silent(limit_ms)`, the child said nothing within the limit;
    `Unread(why)`, the word could not be read (the child's output ended before
    the whole word, or the read failed); `WrongWord`, the child said something
    other than the ready word."""

    comptime UNNAMED: UInt8 = 0
    comptime SILENT: UInt8 = 1
    comptime UNREAD: UInt8 = 2
    comptime WRONG_WORD: UInt8 = 3

    var kind: UInt8
    var limit_ms: Int
    var why: String

    def __init__(out self, kind: UInt8, limit_ms: Int, var why: String):
        """Internal: build a value from its raw parts. Use `Unnamed`, `Silent`,
        `Unread` or `WrongWord`."""
        self.kind = kind
        self.limit_ms = limit_ms
        self.why = why^

    @staticmethod
    def Unnamed() -> Self:
        """The process table has no start time for the child."""
        return Self(Self.UNNAMED, 0, String())

    @staticmethod
    def Silent(limit_ms: Int) -> Self:
        """The child said nothing within `limit_ms`."""
        return Self(Self.SILENT, limit_ms, String())

    @staticmethod
    def Unread(var why: String) -> Self:
        """The word could not be read, for the reason `why`."""
        return Self(Self.UNREAD, 0, why^)

    @staticmethod
    def WrongWord() -> Self:
        """The child said something other than the ready word."""
        return Self(Self.WRONG_WORD, 0, String())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.limit_ms == other.limit_ms
            and self.why == other.why
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the reason, as the Rust error's `Display`."""
        if self.kind == Self.UNNAMED:
            writer.write("the start time of the supervisor cannot be read")
        elif self.kind == Self.SILENT:
            writer.write("the supervisor did not say it is ready within ", duration_text(self.limit_ms))
        elif self.kind == Self.UNREAD:
            writer.write("the supervisor did not say it is ready: ", self.why)
        else:
            writer.write("the supervisor said something other than its ready word")


def _remaining_ms(deadline_ns: UInt64, now_ns: UInt64) -> Int:
    """The milliseconds from `now_ns` to `deadline_ns`, rounded up; 0 once it
    has passed."""
    if now_ns >= deadline_ns:
        return 0
    return Int((deadline_ns - now_ns + 999_999) // 1_000_000)


def _answer[
    C: Clock
](pid: Int32, from_child: Int32, ready: String, limit_ms: Int, clock: C) raises HandshakeError -> SupervisorId:
    """Reads the ready word from the child `pid`'s `from_child` and says who
    the child is. The wait is on the descriptor, until a deadline `limit_ms`
    after the call, read from `clock`: a word that has come is read even when
    the limit is 0."""
    # A child that was never started has no pid, and one that is gone has no
    # start time: neither can be named.
    var named = SupervisorId.of(UInt32(pid)) if pid > 0 else Optional[SupervisorId]()
    if not named:
        raise HandshakeError.Unnamed()
    var want = len(ready.as_bytes())
    var word = List[UInt8]()
    var chunk = List[UInt8](length=max(want, 1), fill=UInt8(0))
    var deadline = clock.now_ns() + UInt64(max(limit_ms, 0)) * 1_000_000
    while len(word) < want:
        var state = proc_wait_readable(from_child, _remaining_ms(deadline, clock.now_ns()))
        if state < 0:
            raise HandshakeError.Unread("waiting for the word failed: errno " + String(-state))
        if state == 0:
            raise HandshakeError.Silent(limit_ms)
        var n = proc_read(from_child, chunk, want - len(word))
        if n < 0:
            raise HandshakeError.Unread("reading the word failed: errno " + String(-n))
        if n == 0:
            raise HandshakeError.Unread("the output ended before the whole word")
        word.extend(Span(chunk)[0:n])
    if word != bytes_of(ready):
        raise HandshakeError.WrongWord()
    return named.value()


def _give_up(mut child: LaunchedChild):
    """Kills the child's process group (the child is its leader) and the
    child, and waits for it."""
    # It may have ended already: both calls then say so, and there is nothing
    # to do.
    _ = child.signal_group(SIGKILL)
    _ = child.signal(SIGKILL)
    _ = child.wait_exit()


def end_supervisor(id: SupervisorId, lease: String):
    """`SIGKILL`s the process group of the supervisor `id` (the supervisor and
    what it runs) when `id.alive()` and the lease directory `lease` holds no
    exit record; nothing otherwise. A supervisor that wrote its record has
    finished its run and only exits after it, so it is left to exit: a kill
    then would cut its exit short (in a coverage build, the profile it writes
    as it exits, which then cannot be read). A record that cannot be read does
    not count. Never signals a pid whose start time differs (a reused pid).
    Komira's `kill_group` refuses a group below 2, so pid 1 is never
    signalled."""
    try:
        if read_exit_record(lease):
            return
    except:
        pass
    # A pid that is not a positive `Int32` names no process: `alive` is false
    # for it too.
    var group = _process_id(id.pid)
    if group and id.alive():
        try:
            kill_group(group.value(), Signal.KILL)
        except:
            pass  # the process may have ended since `alive` looked


struct Supervised(Copyable, Movable, Writable):
    """A container run by a supervisor process: the agent's handle on it.
    Dropping it does nothing to the supervisor or the container (they outlive
    the handle, and the agent)."""

    var _id: SupervisorId
    var _lease: String

    def __init__(out self, id: SupervisorId, var lease: String):
        """Internal: the handle of the supervisor `id` for the lease
        directory `lease`. Use `handshake` or `adopt`."""
        self._id = id
        self._lease = lease^

    @staticmethod
    def handshake[
        C: Clock
    ](
        mut child: LaunchedChild,
        from_child: Int32,
        lease: String,
        ready: String,
        limit_ms: Int,
        clock: C,
    ) raises HandshakeError -> Self:
        """The handle of the supervisor `child`, which the caller has just
        started with its standard output the write end of the pipe whose read
        end is the descriptor `from_child` (the caller keeping no copy of the
        write end, so that the child's exit ends the read) and in a process
        group of its own, for the run in the lease directory `lease`. Returns
        once the child has written `ready` to its stdout. A child that does
        not say it within `limit_ms` (counted from `clock`) is killed (its
        process group) and reaped.

        Raises:
            `HandshakeError`: the child's start time cannot be read, its
            answer is not `ready`, or it gave none within `limit_ms`.
        """
        try:
            var id = _answer(child.pid(), from_child, ready, limit_ms, clock)
            return Self(id, lease)
        except e:
            _give_up(child)
            raise e^

    @staticmethod
    def adopt(lease: String, id: SupervisorId) -> Self:
        """The handle of a run an earlier process started under the supervisor
        `id`, whose lease directory is `lease`. Starts nothing."""
        return Self(id, lease)

    def id(self) -> SupervisorId:
        """The supervisor process."""
        return self._id

    def lease(self) -> String:
        """The lease directory whose exit record this handle reads."""
        return self._lease

    def try_end(self) -> Optional[RunEnd]:
        """How the run ended, or nothing while it runs (without waiting): the
        exit record's end; or, when the supervisor is gone and wrote no
        record, `RunEnd.Failed("the supervisor ended without an exit
        record")`; a record that cannot be read is `RunEnd.Failed("the exit
        record cannot be read: <why>")`. Looking at a run whose supervisor is
        gone also collects the supervisor if it is a zombie of this process."""
        # Looked at before the record: a supervisor that is gone has written
        # its record already, so a record not there then is a record that never
        # will be.
        var alive = self._id.alive()
        if not alive:
            self._id.reap()
        try:
            var record = read_exit_record(self._lease)
            if record:
                return Optional[RunEnd](record.value().end.copy())
            if alive:
                return None
            return Optional[RunEnd](RunEnd.Failed(GONE))
        except e:
            return Optional[RunEnd](RunEnd.Failed("the exit record cannot be read: " + String(e)))

    def run_end(self) -> RunEnd:
        """`try_end`, or `RunEnd.Failed("the run has not ended")` while it
        runs."""
        var end = self.try_end()
        if end:
            return end.value().copy()
        return RunEnd.Failed("the run has not ended")

    def wait[S: Sleeper](self, mut sleeper: S) raises:
        """Waits until `try_end` has an answer, looking every
        `SUPERVISED_POLL_MS` (the wait is `sleeper`'s). May be called again."""
        while not self.try_end():
            sleeper.sleep_ms(SUPERVISED_POLL_MS)

    def force[S: Sleeper](self, mut sleeper: S) raises:
        """Ends the supervisor by force (`end_supervisor`, which leaves one
        that has written its exit record to exit), then waits. The container
        itself is ended by the caller's cgroup kill and `js-contain`'s
        `Oci::remove`, as before."""
        end_supervisor(self._id, self._lease)
        self.wait(sleeper)

    def tail(self) -> LogTail:
        """What the container wrote, from the exit record; empty while there
        is none."""
        var record = self._record()
        if record:
            return record.value().tail.copy()
        return LogTail()

    def finished_ms(self) -> Optional[UInt64]:
        """When the supervisor wrote the exit record (wall clock, milliseconds
        since the Unix epoch), nothing while there is none."""
        var record = self._record()
        if record:
            return Optional[UInt64](record.value().finished_ms)
        return None

    def _record(self) -> Optional[ExitRecord]:
        """The exit record, if there is a readable one."""
        try:
            return read_exit_record(self._lease)
        except:
            return None

    def write_to(self, mut writer: Some[Writer]):
        """Writes the supervisor and the lease directory."""
        writer.write("Supervised(", self._id, ", ", self._lease, ")")
