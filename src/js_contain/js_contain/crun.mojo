# =============================================================================
# crun.mojo: the driver of `crun`: kill, delete, state and the helper run of
# one lease, with the waits and the error texts of the Rust driver.
#
# The port of `crates/js-contain/src/oci/crun.rs` (`JobDrop`, `Crun::kill`,
# `kill_waiting`, `delete_blocking`, `run_helper_blocking`, `blocking`,
# `stdout_within`, `pid`, `wait_until_by`, `wait_gone`, `wait_recorded`,
# `code_of`). The argument lists are komira's `oci_runtime.Crun` (the port of
# what the Rust driver passes through the `runc` crate); the driver owns what
# komira's package does not: which process to start, as whom, and what to do
# when it fails.
#
# The process is a seam: `CrunProcess.capture` runs one `crun` command to its
# end (or to a limit) and says how it ended and what it printed. The
# production conformer, `SystemCrunProcess`, runs it with komira's
# `supervisor` (no pipe, descriptor or signal of its own); a test gives a
# scripted one that records the argument lists. Every wait goes through a
# komira `Clock` and `Sleeper` the caller passes, so no test sleeps or
# measures time.
#
# Not ported here: `Crun::run` and `run_helper` (the asynchronous runs: the
# supervisor's loop owns them, and `CrunDriver.run_arguments` gives it the
# argument list), the host start lock (`start_lock.rs`: host leases are not
# configured), and `Running`.
#
# Differences from the Rust:
# - The environment scrub hook (`EnvScrub`) is a value: `env`, the exact
#   `KEY=VALUE` entries every `crun` process gets (`None`: the daemon's own).
#   Under a `JobDrop` the environment is `PATH=<path>` and `HOME=/` and the
#   working directory `/`, whatever `env` says, as the Rust `env_clear` does.
# - An operating-system failure reads as komira's libc writes it:
#   `crun kill: No such file or directory (errno 2)` where Rust has
#   `crun kill: No such file or directory (os error 2)`.
# - Every call of `crun` (`kill`, `delete`, `state`, the helper run) is given
#   the 120 second call limit; the Rust `kill` has none. A `crun` that is not
#   done at the limit is killed (by its pid, which is not yet reaped, so no
#   other process can have it) and the call fails with
#   `crun <what>: did not finish within <limit>` (the limit written by
#   `duration_text`, as `stdout_within` does). A timed-out `crun kill` is the
#   failure text `did not finish within <limit>`.
# - A path or a container id that komira's `oci_runtime` refuses is
#   `crun <program>: oci_runtime: <why>`.
# - The `pidfd_open` step of `stdout_within` is not there: the child is this
#   process's own and is reaped only by the call that started it.
# =============================================================================

from std.os.path import exists

from clock import Clock
from js_supervise import duration_text
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.errno_text import errno_text
from oci_runtime import ContainerId, Crun, CrunExit, parse_state
from retry import Sleeper
from supervisor import ChildIds, ChildSpec, ChildStdio, Launch, LaunchedChild, SIGKILL
from supervisor.proc_ffi import (
    ReapStatus,
    proc_close,
    proc_kill,
    proc_pipe,
    proc_read_avail,
    proc_reap,
    proc_set_nonblocking,
)

from .words import debug_quoted, lossy_text

# How long a failed `crun kill` or `crun delete` waits for the container's
# state to be removed by the `crun run` that owns it, and a failed `crun kill`
# of a container not yet recorded waits for that run to record it, in
# milliseconds (each wait at most this long).
comptime STATE_REMOVAL_WAIT_MS: Int = 3000
# How long a `crun` command that is waited for may take before it is killed
# and counts as failed, in milliseconds.
comptime CALL_LIMIT_MS: Int = 120_000
# The pause between two looks at a path, in milliseconds.
comptime NAP_MS: Int64 = 10
# The file in a container's state directory that records it, which
# `crun kill` reads: written after the container's process has started.
comptime STATUS_FILE: String = "status"
# The most of each of a command's output streams that is kept, in bytes.
comptime CAPTURE_CAP: Int = 1024 * 1024
# The pause of the production conformer between two looks at a running
# command, in milliseconds.
comptime _TICK_MS: Int64 = 5
# How many bytes one read of a command's output asks for.
comptime _CHUNK: Int = 65536


@fieldwise_init
struct JobIds(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A user and a group id."""

    var uid: UInt32
    var gid: UInt32

    def __eq__(self, other: Self) -> Bool:
        return self.uid == other.uid and self.gid == other.gid


struct JobDrop(Copyable, Equatable, Movable):
    """The user a root daemon runs `crun` as, so that the container's ids are
    the job user's: its `uid` and `gid`, and the `PATH` its `crun` finds the
    id-mapping tools on."""

    var uid: UInt32
    var gid: UInt32
    var path: String

    def __init__(out self, uid: UInt32, gid: UInt32, var path: String):
        self.uid = uid
        self.gid = gid
        self.path = path^

    @staticmethod
    def of(
        job: Optional[JobIds], path: Optional[String], daemon_uid: UInt32
    ) -> Optional[JobDrop]:
        """The drop for the job user `job` (its ids, not root's: a root uid or
        gid gives none), only when the daemon is root (`daemon_uid` 0), with
        `path` (empty when none) as `PATH`."""
        if not job or daemon_uid != 0:
            return None
        var ids = job.value()
        if ids.uid == 0 or ids.gid == 0:
            return None
        var where_ = String()
        if path:
            where_ = path.value().copy()
        return Optional[JobDrop](JobDrop(ids.uid, ids.gid, where_^))

    def environment(self) -> List[String]:
        """The whole environment of a command run under the drop, `PATH`
        then `HOME`, as `KEY=VALUE` entries."""
        return ["PATH=" + self.path, String("HOME=/")]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.uid == other.uid
            and self.gid == other.gid
            and self.path == other.path
        )


struct CrunCommand(Copyable, Movable):
    """One `crun` process to run: the `program`, its `args` (the global
    options, the verb and its words, but not the program), the environment
    (`env`, exact `KEY=VALUE` entries; `None` to inherit the daemon's) and the
    `drop` to run it under, if any (which sets the environment to
    `drop.environment()`, the working directory to `/` and the ids)."""

    var program: String
    var args: List[String]
    var env: Optional[List[String]]
    var drop: Optional[JobDrop]

    def __init__(
        out self,
        var program: String,
        var args: List[String],
        var env: Optional[List[String]],
        var drop: Optional[JobDrop],
    ):
        self.program = program^
        self.args = args^
        self.env = env^
        self.drop = drop^


struct CrunRun(Copyable, Movable):
    """How one `crun` process went: `started` is false (with the system's
    words for why in `why`) when it could not be started; `timed_out` when it
    was killed for not being done at its limit; else `exit` is how it ended,
    and `stdout` and `stderr` what it printed (lossy text, at most
    `CAPTURE_CAP` bytes each)."""

    var started: Bool
    var why: String
    var timed_out: Bool
    var exit: CrunExit
    var stdout: String
    var stderr: String

    def __init__(
        out self,
        started: Bool,
        var why: String,
        timed_out: Bool,
        var exit: CrunExit,
        var stdout: String,
        var stderr: String,
    ):
        self.started = started
        self.why = why^
        self.timed_out = timed_out
        self.exit = exit^
        self.stdout = stdout^
        self.stderr = stderr^

    @staticmethod
    def NotStarted(var why: String) -> Self:
        """The process could not be started, for the reason `why`."""
        return Self(
            False, why^, False, CrunExit(None, None), String(), String()
        )

    @staticmethod
    def TimedOut() -> Self:
        """The process was not done at its limit and was killed."""
        return Self(
            True, String(), True, CrunExit(None, None), String(), String()
        )

    @staticmethod
    def Ended(var exit: CrunExit, var stdout: String, var stderr: String) -> Self:
        """The process ended as `exit` says, having printed `stdout` and
        `stderr`."""
        return Self(True, String(), False, exit^, stdout^, stderr^)


trait CrunProcess(Deinitable, Movable):
    """Runs one `crun` command to its end: the seam between the driver and
    the processes."""

    def capture(mut self, command: CrunCommand, limit_ms: Int) -> CrunRun:
        """Runs `command` with no input, collects its output, and waits for it
        at most `limit_ms` milliseconds; past that it is killed."""
        ...


struct CrunErrorKind(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a call of the driver failed: `REFUSED` (the arguments cannot make a
    `crun` command), `NOT_RUN` (`crun` could not be started), `FAILED` (it ran
    and failed), `TIMED_OUT` (it was not done in time), `BAD_STATE` (what
    `crun state` printed has no pid)."""

    var _v: Int32

    comptime REFUSED = CrunErrorKind(0)
    comptime NOT_RUN = CrunErrorKind(1)
    comptime FAILED = CrunErrorKind(2)
    comptime TIMED_OUT = CrunErrorKind(3)
    comptime BAD_STATE = CrunErrorKind(4)

    def __init__(out self, v: Int32):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the kind."""
        if self._v == 0:
            writer.write("REFUSED")
        elif self._v == 1:
            writer.write("NOT_RUN")
        elif self._v == 2:
            writer.write("FAILED")
        elif self._v == 3:
            writer.write("TIMED_OUT")
        else:
            writer.write("BAD_STATE")


struct CrunError(Copyable, Movable, Writable):
    """A call of the driver that failed: `kind` says which way, and `message`
    is the text the Rust driver gives (`crun kill: ...`, `run <program>:
    ...`). It writes its message."""

    var kind: CrunErrorKind
    var message: String

    def __init__(out self, kind: CrunErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _signal_name(signal: Int32) -> String:
    """The name of a Linux signal number, as Rust writes it."""
    var names: List[String] = [
        "SIGHUP", "SIGINT", "SIGQUIT", "SIGILL", "SIGTRAP", "SIGABRT",
        "SIGBUS", "SIGFPE", "SIGKILL", "SIGUSR1", "SIGSEGV", "SIGUSR2",
        "SIGPIPE", "SIGALRM", "SIGTERM", "SIGSTKFLT", "SIGCHLD", "SIGCONT",
        "SIGSTOP", "SIGTSTP", "SIGTTIN", "SIGTTOU", "SIGURG", "SIGXCPU",
        "SIGXFSZ", "SIGVTALRM", "SIGPROF", "SIGWINCH", "SIGIO", "SIGPWR",
        "SIGSYS",
    ]  # fmt: skip
    var at = Int(signal) - 1
    if at >= 0 and at < len(names):
        return names[at]
    return String("SIG") + String(Int(signal))


def exit_status_text(exit: CrunExit) -> String:
    """How an exit reads in an error, as Rust's `ExitStatus` writes it:
    `exit status: 3`, `signal: 9 (SIGKILL)`."""
    if exit.code:
        return "exit status: " + String(exit.code.value())
    if exit.signal:
        var n = exit.signal.value()
        return "signal: " + String(n) + " (" + _signal_name(n) + ")"
    return String("unknown status")


def code_of(exit: CrunExit) -> Int32:
    """The exit code `crun` ended with as a shell reports it: the code of a
    `crun` that exited, `128` plus the signal of one a signal ended (so a
    `crun` killed by `SIGKILL` is 137), and 128 for any other status."""
    return exit.shell_code()


def wait_until_path[
    C: Clock, S: Sleeper
](
    path: String,
    or_exists: String,
    limit_ms: Int,
    clock: C,
    mut sleeper: S,
) -> Bool:
    """Whether `path` is gone (or, when `or_exists` is not empty, that file
    exists), looking again after each pause of `NAP_MS` until `limit_ms` has
    passed by `clock`. It looks at least once, and does not pause when the
    first look answers."""
    var deadline = clock.now_ns() + UInt64(max(limit_ms, 0)) * 1_000_000
    while True:
        if not exists(path):
            return True
        if or_exists.byte_length() > 0 and exists(or_exists):
            return True
        if clock.now_ns() >= deadline:
            return False
        try:
            sleeper.sleep_ms(NAP_MS)
        except:
            pass  # A pause that fails is no pause: the next look is the wait.


def wait_gone[
    C: Clock, S: Sleeper
](path: String, limit_ms: Int, clock: C, mut sleeper: S) -> Bool:
    """Whether `path` is gone, polling until `limit_ms` has passed."""
    return wait_until_path(path, String(), limit_ms, clock, sleeper)


def wait_recorded[
    C: Clock, S: Sleeper
](state: String, limit_ms: Int, clock: C, mut sleeper: S) -> Bool:
    """Whether the state directory `state` holds its `STATUS_FILE` or is gone,
    polling until `limit_ms` has passed."""
    return wait_until_path(
        state, state + "/" + STATUS_FILE, limit_ms, clock, sleeper
    )


def _failed_text(reply: CrunRun, limit_ms: Int) -> String:
    """How a command that ran and did not succeed reads in the error of a
    kill: the `runc` crate's `CommandFailed` text."""
    if reply.timed_out:
        return "did not finish within " + duration_text(limit_ms)
    return (
        "Runc command failed: status="
        + exit_status_text(reply.exit)
        + ', stdout="'
        + reply.stdout
        + '", stderr="'
        + reply.stderr
        + '"'
    )


def _succeeded(reply: CrunRun) -> Bool:
    if not reply.started or reply.timed_out:
        return False
    if not reply.exit.code:
        return False
    return reply.exit.code.value() == 0


struct CrunDriver(Copyable, Movable):
    """The driver of one `crun` runtime: the `program` (an absolute path: no
    search is made), the `env` every process gets (`None`: the daemon's
    own), and the `job` drop a root daemon runs it under (`None`: as the
    daemon)."""

    var program: String
    var env: Optional[List[String]]
    var job: Optional[JobDrop]

    def __init__(
        out self,
        var program: String,
        var env: Optional[List[String]] = None,
        var job: Optional[JobDrop] = None,
    ):
        self.program = program^
        self.env = env^
        self.job = job^

    def as_daemon(self) -> CrunDriver:
        """The same runtime run as the daemon itself (no drop): for a lease
        the daemon owns."""
        return CrunDriver(self.program.copy(), self.env.copy(), None)

    @staticmethod
    def state_dir(lease: String) -> String:
        """The state directory of a lease's `crun`: `<lease>/crun`."""
        return lease + "/crun"

    @staticmethod
    def log_path(lease: String) -> String:
        """The JSON log of a lease's `crun`: `<lease>/crun.log`."""
        return lease + "/crun.log"

    def _command(self, var args: List[String]) -> CrunCommand:
        """The command of `args`: with the drop's environment under a drop."""
        var env = self.env.copy()
        if self.job:
            env = Optional[List[String]](self.job.value().environment())
        return CrunCommand(
            self.program.copy(), args^, env^, self.job.copy()
        )

    def _refused(self, why: String) -> CrunError:
        return CrunError(
            CrunErrorKind.REFUSED, "crun " + self.program + ": " + why
        )

    def _client(self, lease: String, with_log: Bool) raises CrunError -> Crun:
        """The argument lists of the lease's state directory, with its JSON log
        for a `kill`, none for the blocking calls."""
        try:
            if with_log:
                return Crun(
                    Self.state_dir(lease),
                    Optional[String](Self.log_path(lease)),
                )
            return Crun(Self.state_dir(lease))
        except e:
            raise self._refused(String(e))

    def _id(self, id: String) raises CrunError -> ContainerId:
        try:
            return ContainerId(id)
        except e:
            raise self._refused(String(e))

    def run_arguments(
        self, lease: String, id: String
    ) raises CrunError -> List[String]:
        """The argument list of the `crun` that runs the lease's container `id`
        to its end: `--root <lease>/crun --log <lease>/crun.log --log-format
        json run --bundle <lease>/bundle <id>`.

        Raises:
            `CrunError` (`REFUSED`): a path that is not absolute or an id
            `crun` would refuse.
        """
        var client = self._client(lease, True)
        var cid = self._id(id)
        try:
            return client.run(cid, lease + "/bundle")
        except e:
            raise self._refused(String(e))

    def _within[
        P: CrunProcess
    ](
        self,
        mut proc: P,
        var args: List[String],
        what: String,
        limit_ms: Int,
    ) raises CrunError -> String:
        """Runs `crun <args>` and waits at most `limit_ms`: what it printed on
        stdout when it exits 0.

        Raises:
            `CrunError`: `NOT_RUN` (`run <program>: <why>`), `TIMED_OUT`
            (`crun <what>: did not finish within <limit>`), `FAILED`
            (`crun <what>: <status>: <stderr, trimmed>`).
        """
        var reply = proc.capture(self._command(args^), limit_ms)
        if not reply.started:
            raise CrunError(
                CrunErrorKind.NOT_RUN, "run " + self.program + ": " + reply.why
            )
        if reply.timed_out:
            raise CrunError(
                CrunErrorKind.TIMED_OUT,
                "crun "
                + what
                + ": did not finish within "
                + duration_text(limit_ms),
            )
        if not _succeeded(reply):
            raise CrunError(
                CrunErrorKind.FAILED,
                "crun "
                + what
                + ": "
                + exit_status_text(reply.exit)
                + ": "
                + String(reply.stderr.strip()),
            )
        return reply.stdout.copy()

    def _kill_once[
        P: CrunProcess
    ](
        self,
        mut proc: P,
        var args: List[String],
    ) raises CrunError -> Optional[String]:
        """One `crun kill`: nothing once it signalled, the failure when `crun`
        ran and refused.

        Raises:
            `CrunError` (`NOT_RUN`): `crun kill: <why>` when it cannot be run.
        """
        var reply = proc.capture(self._command(args^), CALL_LIMIT_MS)
        if not reply.started:
            raise CrunError(
                CrunErrorKind.NOT_RUN, "crun kill: " + reply.why
            )
        if _succeeded(reply):
            return None
        return Optional[String](_failed_text(reply, CALL_LIMIT_MS))

    def kill[
        P: CrunProcess, C: Clock, S: Sleeper
    ](
        self,
        lease: String,
        id: String,
        signal: UInt32,
        mut proc: P,
        clock: C,
        mut sleeper: S,
        wait_ms: Int = STATE_REMOVAL_WAIT_MS,
    ) raises CrunError:
        """Sends signal number `signal` to the container `id` of the lease. A
        container with no state (it has ended, or `crun run` has not begun to
        make it) has nothing to signal, which is not an error. A container
        `crun run` has started but not yet recorded (its state has no
        `STATUS_FILE` yet) is signalled once it is recorded. A kill that fails
        while the state stays unrecorded returns its failure after waiting at
        most `wait_ms` for the record and at most `wait_ms` again for the state
        to go.

        Raises:
            `CrunError`: `REFUSED`; `NOT_RUN` (`crun kill: <why>`); `FAILED`
            (`crun kill: Runc command failed: status=<status>, stdout="..",
            stderr=".."`) when the container is still there after the waits.
        """
        var client = self._client(lease, True)
        var cid = self._id(id)
        var state = Self.state_dir(lease) + "/" + id
        # Looked at before the kill, so that a status file seen after a failed
        # kill is known to have been written after the kill read it.
        var was_recorded = exists(state + "/" + STATUS_FILE)
        var first = self._kill_once(proc, client.kill(cid, signal))
        if not first:
            return
        var failed = first.value().copy()
        # `crun run` makes the state directory, starts the container's process
        # and only then writes the status file, which `crun kill` reads to find
        # the container: a kill in between fails on the missing file. Once the
        # file is there the kill reaches it, so it is sent then, once.
        if not was_recorded:
            var settled = wait_recorded(state, wait_ms, clock, sleeper)
            if settled and exists(state + "/" + STATUS_FILE):
                var again = self._kill_once(proc, client.kill(cid, signal))
                if not again:
                    return
                failed = again.value().copy()
        # `crun` ran and refused. A container that ended as the kill came
        # leaves a kill that fails on the missing file; once its state is gone
        # the container is over, which is what the kill was for.
        if wait_gone(state, wait_ms, clock, sleeper):
            return
        raise CrunError(CrunErrorKind.FAILED, "crun kill: " + failed)

    def delete_blocking[
        P: CrunProcess, C: Clock, S: Sleeper
    ](
        self,
        lease: String,
        id: String,
        mut proc: P,
        clock: C,
        mut sleeper: S,
        wait_ms: Int = STATE_REMOVAL_WAIT_MS,
    ) raises CrunError:
        """Deletes the container `id`, killing it first if it runs (`delete
        --force`); one `crun` does not know is not an error with `--force`. A
        delete that fails is no error once the container's state directory is
        gone, waiting at most `wait_ms` for it to go (a `crun run` killed with
        its container deletes its own state as it exits, and a `crun delete`
        that lost that race fails on what it listed).

        Raises:
            `CrunError`: `REFUSED`, `NOT_RUN` (`run <program>: <why>`),
            `FAILED` (`crun delete: <status>: <stderr>`).
        """
        var client = self._client(lease, False)
        var cid = self._id(id)
        var failure = Optional[CrunError]()
        try:
            _ = self._within(proc, client.delete(cid), "delete", CALL_LIMIT_MS)
        except e:
            failure = Optional[CrunError](e.copy())
        if not failure:
            return
        var state = Self.state_dir(lease) + "/" + id
        if wait_gone(state, wait_ms, clock, sleeper):
            return
        raise failure.take()

    def pid[
        P: CrunProcess
    ](
        self, lease: String, id: String, mut proc: P
    ) raises CrunError -> UInt64:
        """The pid, on the host, of the first process of the running container
        `id` of the lease (`crun state`).

        Raises:
            `CrunError`: as `_within`; `BAD_STATE`
            (`crun state: no pid in "<text>"`) when the state has no pid.
        """
        var client = self._client(lease, False)
        var cid = self._id(id)
        var text = self._within(proc, client.state(cid), "state", CALL_LIMIT_MS)
        try:
            return parse_state(text).pid
        except:
            raise CrunError(
                CrunErrorKind.BAD_STATE,
                "crun state: no pid in " + debug_quoted(String(text.strip())),
            )

    def container_pid[
        P: CrunProcess
    ](
        self, lease: String, id: String, mut proc: P
    ) raises CrunError -> UInt32:
        """`pid`, as a process id: `crun state: pid <n> is not a pid` for one
        that does not fit in 32 bits."""
        var pid = self.pid(lease, id, proc)
        if pid > UInt64(UInt32.MAX):
            raise CrunError(
                CrunErrorKind.BAD_STATE,
                "crun state: pid " + String(pid) + " is not a pid",
            )
        return UInt32(pid)

    def run_helper_blocking[
        P: CrunProcess
    ](
        self, state: String, id: String, bundle: String, mut proc: P
    ) raises CrunError:
        """Runs the helper bundle `bundle` (`crun --root <state> run --bundle
        <bundle> <id>`) and waits: for the clean of a lease that has files only
        a user namespace can delete.

        Raises:
            `CrunError`: as `_within`, with `run (helper)` as the call.
        """
        var cid = self._id(id)
        var args = List[String]()
        try:
            args = Crun(state).run(cid, bundle)
        except e:
            raise self._refused(String(e))
        _ = self._within(proc, args^, "run (helper)", CALL_LIMIT_MS)


def child_spec_of(command: CrunCommand) -> ChildSpec:
    """The komira `ChildSpec` of `command`: its program and arguments, its
    environment when it has one (the drop's, under a drop), and the working
    directory `/` under a drop."""
    var spec = ChildSpec(command.program)
    for i in range(len(command.args)):
        spec.with_arg(command.args[i])
    if command.env:
        spec.set_env(command.env.value().copy())
    if command.drop:
        spec.set_cwd("/")
    return spec^


def child_launch_of(command: CrunCommand, stdio: ChildStdio) -> Launch:
    """The komira `Launch` of `command` on the descriptors `stdio`: under a
    drop, as its uid and gid with no supplementary group."""
    var launch = Launch(stdio)
    if command.drop:
        launch.set_ids(
            ChildIds(
                command.drop.value().uid,
                command.drop.value().gid,
                List[UInt32](),
            )
        )
    return launch^


def _exit_of(status: ReapStatus) -> CrunExit:
    if status.exited:
        return CrunExit(Optional[Int32](status.exit_code), None)
    if status.signaled:
        return CrunExit(None, Optional[Int32](status.signal))
    return CrunExit(None, None)


def _keep(mut buf: List[UInt8], chunk: List[UInt8], n: Int):
    """Adds the first `n` bytes of `chunk` to `buf`, up to `CAPTURE_CAP` in
    all; the rest is dropped."""
    var room = CAPTURE_CAP - len(buf)
    var take = min(n, room)
    if take > 0:
        buf.extend(Span(chunk)[0:take])


struct SystemCrunProcess[C: Clock, S: Sleeper](CrunProcess, Movable):
    """Runs the commands as processes of this machine, on komira's
    `supervisor`: the command's output on two pipes read without blocking, its
    end by `proc_reap`, the limit by `clock`, the pause between looks by
    `sleeper`."""

    var clock: Self.C
    var sleeper: Self.S

    def __init__(out self, var clock: Self.C, var sleeper: Self.S):
        self.clock = clock^
        self.sleeper = sleeper^

    def capture(mut self, command: CrunCommand, limit_ms: Int) -> CrunRun:
        """Runs `command` with no input (`/dev/null`) and its two output
        streams collected, at most `limit_ms` milliseconds; past that the
        process is killed."""
        var out_read = Int32(-1)
        var out_write = Int32(-1)
        var err_read = Int32(-1)
        var err_write = Int32(-1)
        if proc_pipe(out_read, out_write) != 0:
            return CrunRun.NotStarted("the pipe of the output cannot be made")
        if proc_pipe(err_read, err_write) != 0:
            proc_close(out_read)
            proc_close(out_write)
            return CrunRun.NotStarted("the pipe of the output cannot be made")
        var no_input = Int32(-1)
        try:
            var devnull = openat(at_cwd(), "/dev/null", OpenFlags.READ_ONLY)
            no_input = devnull.raw()
            var launched = self._launch(
                command, no_input, out_write, err_write
            )
            _ = devnull.raw()  # The descriptor stays open until the child has it.
            proc_close(out_write)
            proc_close(err_write)
            if launched <= 0:
                proc_close(out_read)
                proc_close(err_read)
                return CrunRun.NotStarted(errno_text(Int(-launched)))
            return self._collect(launched, out_read, err_read, limit_ms)
        except e:
            proc_close(out_read)
            proc_close(out_write)
            proc_close(err_read)
            proc_close(err_write)
            return CrunRun.NotStarted(String(e))

    def _launch(
        self,
        command: CrunCommand,
        no_input: Int32,
        out_write: Int32,
        err_write: Int32,
    ) -> Int32:
        """Starts `command`; its pid, or the negative errno."""
        var spec = child_spec_of(command)
        var launch = child_launch_of(
            command, ChildStdio(no_input, out_write, err_write)
        )
        var child = LaunchedChild()
        return child.spawn(spec, launch)

    def _collect(
        mut self,
        pid: Int32,
        out_read: Int32,
        err_read: Int32,
        limit_ms: Int,
    ) -> CrunRun:
        """Reads the two streams of the running child `pid` until it has ended
        and what it printed is read, or the limit passes; closes the read
        ends."""
        _ = proc_set_nonblocking(out_read)
        _ = proc_set_nonblocking(err_read)
        var out = List[UInt8]()
        var err = List[UInt8]()
        var chunk = List[UInt8](length=_CHUNK, fill=UInt8(0))
        var out_open = True
        var err_open = True
        var exited = False
        var how = CrunExit(None, None)
        var timed_out = False
        var deadline = (
            self.clock.now_ns() + UInt64(max(limit_ms, 0)) * 1_000_000
        )
        while True:
            # What the child wrote before it ended is in the pipes by the time
            # it is reaped, so a look that began after the reap is the last.
            var ended_before = exited
            var progressed = False
            if out_open:
                var got = proc_read_avail(out_read, chunk, _CHUNK)
                if got.bytes > 0:
                    _keep(out, chunk, got.bytes)
                    progressed = True
                elif got.eof or got.error:
                    out_open = False
            if err_open:
                var got = proc_read_avail(err_read, chunk, _CHUNK)
                if got.bytes > 0:
                    _keep(err, chunk, got.bytes)
                    progressed = True
                elif got.eof or got.error:
                    err_open = False
            if not exited:
                var status = proc_reap(pid, True)
                if status.collected:
                    exited = True
                    how = _exit_of(status)
                elif status.error:
                    exited = True
            if ended_before and not progressed:
                break
            if not exited and self.clock.now_ns() >= deadline:
                timed_out = True
                _ = proc_kill(pid, SIGKILL)
                _ = proc_reap(pid, False)
                break
            if not progressed:
                try:
                    self.sleeper.sleep_ms(_TICK_MS)
                except:
                    pass  # A pause that fails is no pause: the next look is the wait.
        proc_close(out_read)
        proc_close(err_read)
        if timed_out:
            return CrunRun.TimedOut()
        return CrunRun.Ended(how^, lossy_text(out), lossy_text(err))
