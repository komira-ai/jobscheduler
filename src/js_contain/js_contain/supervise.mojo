# =============================================================================
# supervise.mojo: starting the supervisor of a run: the process that runs one
# `crun` to its end and records how it ended, so that the run outlives the
# agent that started it.
#
# The port of `start_supervised` of `crates/js-contain/src/oci/supervise.rs`
# (its handshake is `js_supervise.Supervised.handshake`; adopting a run is
# `Supervised.adopt`, which starts nothing). The supervisor is the daemon's own
# program in its supervise mode, started as
#
#   <daemon> <supervise word> <crun> <lease dir> <name> <file cap> <tail bytes> <drain grace ms>
#
# (the lease directory is the fourth word counting the program, which is what
# `js_supervise.names_lease` checks), with no input, its standard output the
# write end of a pipe the handshake reads the ready word from, its standard
# error `/dev/null`, in a session and process group of its own, and as the job
# user when the daemon drops to one.
#
# Not ported: the supervise mode itself (`supervise::run`: the process the
# command above starts), which the agent's program dispatches to, and the
# signal block of `block_stop_signals` (komira has no call for it; the
# supervisor is protected by its own session instead, as the handshake's
# `js_supervise` README says).
#
# Differences from the Rust:
# - The daemon's path (the installed copy, `<scratch>/oci-bin/daemon`) is a
#   parameter; nothing here reads the running executable.
# - The environment of the supervisor is `env` (`None`: the daemon's own), or
#   `PATH=<path>` and `HOME=/` under a drop, as `crun.mojo` does for `crun`.
# - A process that cannot be started reads `<errno text> (errno N)`, as komira's
#   libc writes it, where Rust has `(os error N)`.
# - The handshake's deadline is read from a komira `Clock` the caller passes.
# =============================================================================

from clock import Clock
from js_supervise import (
    READY,
    READY_WAIT_MS,
    Supervised,
    exit_record_path,
    note_supervisor,
)
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.errno_text import errno_text
from libc.path_calls import lstat
from supervisor import ChildStdio, LaunchedChild
from supervisor.proc_ffi import proc_close, proc_pipe

from .crun import CrunCommand, JobDrop, child_launch_of, child_spec_of


struct SuperviseErrorKind(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a supervisor was not started: `ALREADY_RECORDED` (the lease has an
    exit record), `NOT_STARTED` (the process or its pipe could not be made),
    `HANDSHAKE` (it did not say it is ready)."""

    var _v: Int32

    comptime ALREADY_RECORDED = SuperviseErrorKind(0)
    comptime NOT_STARTED = SuperviseErrorKind(1)
    comptime HANDSHAKE = SuperviseErrorKind(2)

    def __init__(out self, v: Int32):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the kind."""
        if self._v == 0:
            writer.write("ALREADY_RECORDED")
        elif self._v == 1:
            writer.write("NOT_STARTED")
        else:
            writer.write("HANDSHAKE")


struct SuperviseError(Copyable, Movable, Writable):
    """A supervisor that was not started: `kind` says why, `message` is the
    text the Rust start gives. It writes its message."""

    var kind: SuperviseErrorKind
    var message: String

    def __init__(out self, kind: SuperviseErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct SupervisorStart(Copyable, Movable):
    """What starts a supervisor, apart from the lease: the `daemon` program
    (the installed copy of the daemon's binary), its `supervise_word` (the
    mode, `__supervise-run`), the `crun` program it runs, the limits of the
    output it keeps (`file_cap` bytes a stream in files, `tail_bytes` in the
    record, `drain_grace_ms` to wait for the readers after `crun` ends), the
    environment (`env`, `None`: the daemon's own) and the `job` drop (`None`:
    as the daemon)."""

    var daemon: String
    var supervise_word: String
    var crun: String
    var file_cap: UInt64
    var tail_bytes: UInt64
    var drain_grace_ms: UInt64
    var env: Optional[List[String]]
    var job: Optional[JobDrop]

    def __init__(
        out self,
        var daemon: String,
        var supervise_word: String,
        var crun: String,
        file_cap: UInt64,
        tail_bytes: UInt64,
        drain_grace_ms: UInt64,
        var env: Optional[List[String]] = None,
        var job: Optional[JobDrop] = None,
    ):
        self.daemon = daemon^
        self.supervise_word = supervise_word^
        self.crun = crun^
        self.file_cap = file_cap
        self.tail_bytes = tail_bytes
        self.drain_grace_ms = drain_grace_ms
        self.env = env^
        self.job = job^


def supervisor_arguments(
    start: SupervisorStart, lease: String, name: String
) -> List[String]:
    """The arguments of the supervisor's command line, after the program: the
    supervise word, `crun`'s program, the lease directory, the container's
    name, the file cap, the tail bytes and the drain grace in milliseconds."""
    return [
        start.supervise_word.copy(),
        start.crun.copy(),
        lease.copy(),
        name.copy(),
        String(start.file_cap),
        String(start.tail_bytes),
        String(start.drain_grace_ms),
    ]



def start_supervised[
    C: Clock
](
    start: SupervisorStart, lease: String, name: String, clock: C
) raises SuperviseError -> Supervised:
    """Starts the supervisor of the run `name` in the lease directory `lease`
    and returns its handle once it has said it is ready (within
    `READY_WAIT_MS`); it notes the supervisor in the lease's `supervisor` file,
    best effort. A supervisor that does not say it is ready is killed (its
    process group) and reaped by the handshake.

    Raises:
        `SuperviseError`: `ALREADY_RECORDED` (`<record path>: an exit record is
        already there`) when the lease has an exit record (even a link),
        `NOT_STARTED` when the process cannot be started, `HANDSHAKE` with the
        text of the `HandshakeError`.
    """
    var record = exit_record_path(lease)
    var there = False
    try:
        there = Bool(lstat(record))
    except:
        there = False  # What cannot be looked at is no record.
    if there:
        raise SuperviseError(
            SuperviseErrorKind.ALREADY_RECORDED,
            record + ": an exit record is already there",
        )
    var env = start.env.copy()
    if start.job:
        env = Optional[List[String]](start.job.value().environment())
    var command = CrunCommand(
        start.daemon.copy(),
        supervisor_arguments(start, lease, name),
        env^,
        start.job.copy(),
    )
    var out_read = Int32(-1)
    var out_write = Int32(-1)
    if proc_pipe(out_read, out_write) != 0:
        raise SuperviseError(
            SuperviseErrorKind.NOT_STARTED,
            "the pipe of the supervisor cannot be made",
        )
    var launched = Int32(-1)
    var child = LaunchedChild()
    try:
        var no_input = openat(at_cwd(), "/dev/null", OpenFlags.READ_ONLY)
        var no_errors = openat(at_cwd(), "/dev/null", OpenFlags.WRITE_ONLY)
        var spec = child_spec_of(command)
        var launch = child_launch_of(
            command, ChildStdio(no_input.raw(), out_write, no_errors.raw())
        )
        launch.set_new_session()
        launched = child.spawn(spec, launch)
        _ = no_input.raw()  # Open until the child has its copy.
        _ = no_errors.raw()
    except e:
        proc_close(out_read)
        proc_close(out_write)
        raise SuperviseError(SuperviseErrorKind.NOT_STARTED, String(e))
    proc_close(out_write)
    if launched <= 0:
        proc_close(out_read)
        raise SuperviseError(
            SuperviseErrorKind.NOT_STARTED, errno_text(Int(-launched))
        )
    var supervised: Supervised
    try:
        supervised = Supervised.handshake(
            child, out_read, lease, READY, READY_WAIT_MS, clock
        )
    except e:
        proc_close(out_read)
        raise SuperviseError(SuperviseErrorKind.HANDSHAKE, String(e))
    proc_close(out_read)
    note_supervisor(lease, supervised.id())
    return supervised^
