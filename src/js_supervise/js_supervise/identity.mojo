# =============================================================================
# identity.mojo: the identity of a supervisor process: its pid and its start
# time.
#
# The port of `SupervisorId` of `crates/js-supervise/src/lib.rs`, with `linux.rs`
# and `macos.rs` behind it. The process table is read through komira:
# `supervisor.process_identity` (the pid and the start time, from `/proc` on
# Linux and `proc_pidinfo` on macOS, with the alive check), `libc.path_calls.lstat`
# (the owner of `/proc/<pid>`), `macos_sys.short_info` (the effective user on
# macOS) and `supervisor.proc_ffi.proc_reap` (the collect of an ended child).
# The Rust `stat_of`, `parse_stat` and `state_letter` are komira's own now and
# are not ported; the zombie state that `reap` reads from the state letter is
# `process_identity` found and `ProcessIdentity.alive` false.
#
# The pid is a `UInt32` as in Rust; a pid that is not a positive `Int32` names
# no process. On macOS komira has no `sysctl(KERN_PROCARGS2)` call, so
# `supervises` cannot read a command line there: it raises an `IdentityError`
# that says so, and does not answer `False` for a process it could not look at.
# =============================================================================

from std.sys.info import CompilationTarget

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.path_calls import lstat
from macos_sys import MacSysError, short_info
from supervisor import ProcessIdentity, process_identity
from supervisor.proc_ffi import proc_reap

from ._fdio import read_fd
from .command_line import names_lease, split_nul

# The most bytes of a command line `supervises` reads.
comptime _MAX_COMMAND_LINE: Int = 4 * 1024 * 1024


struct IdentityError(Copyable, Equatable, Movable, Writable):
    """Why the identity of a process could not be asked: the process (`pid`)
    and the reason in words."""

    var pid: UInt32
    var reason: String

    def __init__(out self, pid: UInt32, var reason: String):
        """The failure `reason` of the process `pid`."""
        self.pid = pid
        self.reason = reason^

    def __eq__(self, other: Self) -> Bool:
        return self.pid == other.pid and self.reason == other.reason

    def write_to(self, mut writer: Some[Writer]):
        """Writes `process <pid>: <reason>`."""
        writer.write("process ", self.pid, ": ", self.reason)


def no_argument_area(pid: UInt32) -> IdentityError:
    """The refusal of `supervises` on macOS: the argument area of the process
    `pid` cannot be read, because komira's `macos_sys` has no
    `sysctl(KERN_PROCARGS2)` call."""
    return IdentityError(
        pid,
        "the command line cannot be read on macOS: komira's macos_sys has no sysctl(KERN_PROCARGS2) call",
    )


def _process_id(pid: UInt32) -> Optional[Int32]:
    """`pid` as a process id the process table takes: a positive `Int32`."""
    if pid == 0 or pid > UInt32(Int32.MAX):
        return None
    return Optional[Int32](Int32(pid))


def darwin_runs_as(pid: UInt32, uid: UInt32) raises MacSysError -> Bool:
    """Whether the process `pid` runs as `uid`, by its effective user as
    `proc_pidinfo` reports it. Only macOS answers: elsewhere the call raises
    the `MacSysError` of `macos_sys`, `ENOSYS`.

    Raises:
        `MacSysError`, from `macos_sys.short_info`.
    """
    var found = short_info(Int32(pid))
    return Bool(found) and found.value().uid == uid


struct SupervisorId(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The identity of a supervisor process: its pid and its start time, which
    together name one process for as long as the host runs. The start time is
    in the unit of the host's process table: on Linux clock ticks since boot
    (field 22 of `/proc/<pid>/stat`), on macOS microseconds since the Unix
    epoch. It is only compared with a start time read on the same host."""

    # The process id.
    var pid: UInt32
    # The start time of the process, in the unit of the host's process table.
    var start: UInt64

    def __init__(out self, pid: UInt32, start: UInt64):
        """The identity of the process `pid` that started at `start`."""
        self.pid = pid
        self.start = start

    def __eq__(self, other: Self) -> Bool:
        return self.pid == other.pid and self.start == other.start

    @staticmethod
    def of(pid: UInt32) -> Optional[Self]:
        """The identity of the process `pid` now; nothing when the process
        table has no such process."""
        var id = _process_id(pid)
        if not id:
            return None
        var found = process_identity(id.value())
        if not found:
            return None
        return Optional[Self](Self(pid, found.value().start))

    def alive(self) -> Bool:
        """Whether the process it names still runs: the process table has the
        same start time for its pid, and it is not a zombie."""
        var id = _process_id(self.pid)
        if not id:
            return False
        return ProcessIdentity(pid=id.value(), start=self.start).alive()

    def reap(self):
        """Collects the exit status of the process it names when it has ended
        and is still a zombie (the process table has the same start time and
        it is not alive), so that it does not stay one. A supervisor an
        earlier process started and this one adopted (see
        `Supervised.adopt`) is a child of this process after an in-place
        restart of the agent, and nothing else collects it. The status is of
        no use and the call does nothing else: a process that is not this
        one's child, or is already collected, is left alone. A zombie is named
        by its pid until it is collected, so the pid cannot be another
        process's. On macOS `proc_pidinfo` gives no answer for a zombie, so
        there it collects nothing."""
        var id = _process_id(self.pid)
        if not id:
            return
        var found = process_identity(id.value())
        if not found or found.value().start != self.start:
            return
        if found.value().alive():
            return
        _ = proc_reap(id.value(), True)

    def runs_as(self, uid: UInt32) -> Bool:
        """Whether the process it names runs as the user `uid` (on Linux the
        owner of its `/proc` entry, on macOS its effective user). A process
        that is not there, or whose entry cannot be read, runs as nobody."""
        var id = _process_id(self.pid)
        if not id:
            return False
        comptime if CompilationTarget.is_macos():
            try:
                return darwin_runs_as(self.pid, uid)
            except:
                return False
        else:
            try:
                var entry = lstat("/proc/" + String(self.pid))
                if not entry:
                    return False
                return entry.value().uid == uid
            except:
                return False

    def supervises(self, lease: String) raises IdentityError -> Bool:
        """Whether the process it names is the supervisor of the lease
        directory `lease`: its command line, which the arm that started it
        sets, names `lease` as the lease (`<daemon> <mode> <crun> <lease>
        ...`). Another lease's supervisor names its own. A process that is
        gone, or whose command line cannot be read, supervises none.

        Raises:
            `IdentityError` on macOS, where komira has no call that reads a
            command line (see `no_argument_area`).
        """
        comptime if CompilationTarget.is_macos():
            raise no_argument_area(self.pid)
        else:
            try:
                var flags = OpenFlags.READ_ONLY
                var fd = openat(at_cwd(), "/proc/" + String(self.pid) + "/cmdline", flags)
                var read = read_fd(fd.raw(), _MAX_COMMAND_LINE)
                _ = fd^
                return read.errno == 0 and names_lease(split_nul(Span(read.bytes)), lease)
            except:
                return False

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<pid>@<start>`."""
        writer.write(self.pid, "@", self.start)
