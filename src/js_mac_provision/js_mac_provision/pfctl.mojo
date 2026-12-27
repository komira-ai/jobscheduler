# =============================================================================
# pfctl.mojo: `pfctl`, behind a seam: every call the package makes goes through `Pfctl`, so the logic of install,
# check and remove is tested against a fake on every platform.
#
# The port of `crates/js-mac-provision/src/pfctl.rs`.
#
# Differences from the Rust code:
# - the program is an argument of `Pfctl.run`, not a field of the runner: the Rust runner is built from the path
#   (`SystemPfctl::new(path)`), and `apply` builds one per flags file with a closure. A Mojo trait method cannot
#   hand a runner out without sharing it, so `Provisioner` and `Config` carry the program and every call names it;
#   `SystemPfctl` holds nothing;
# - the real runner starts the program with `komira`'s `supervisor.LaunchedChild` on three descriptors it opens
#   itself (a null input and one pipe for each output), and on macOS with the program's privacy (TCC)
#   responsibility disclaimed, as the Rust one does through `js_mac_session::disclaim::Program`. The two outputs are
#   read together, so neither pipe fills while the other is read. The path is used as given (no PATH search).
# =============================================================================

from std.sys.info import CompilationTarget

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.errno_text import errno_text
from libc.owned_fd import OwnedFd
from libc.pipe import Pipe, make_pipe
from libc.sys_error import SysError
from supervisor import ChildSpec, ChildStdio, Launch, LaunchedChild, Supervisor

from ._text import debug_str
from .io_error import IoError

# Where macOS keeps `pfctl`.
comptime SYSTEM_PFCTL = "/sbin/pfctl"
# The null device, the standard input of the program.
comptime _NULL_DEVICE = "/dev/null"


struct Output(Copyable, Movable, Equatable, Writable):
    """What a `pfctl` run printed and how it ended: `code` is the exit code (empty when a signal ended the run),
    `stdout` and `stderr` the two streams."""

    var code: Optional[Int]
    var stdout: String
    var stderr: String

    def __init__(out self, code: Optional[Int], var stdout: String, var stderr: String):
        self.code = code
        self.stdout = stdout^
        self.stderr = stderr^

    def success(self) -> Bool:
        """Whether it exited with 0."""
        return Bool(self.code) and self.code.value() == 0

    def combined(self) -> String:
        """Standard output, a newline, then standard error: `pfctl -E` prints its token on either, depending on
        the release."""
        return self.stdout + "\n" + self.stderr

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.code) != Bool(other.code):
            return False
        if Bool(self.code) and self.code.value() != other.code.value():
            return False
        return self.stdout == other.stdout and self.stderr == other.stderr

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the exit code (`signal` when none), then the two streams."""
        if self.code:
            writer.write("exit ", self.code.value())
        else:
            writer.write("signal")
        writer.write(", stdout ", debug_str(self.stdout), ", stderr ", debug_str(self.stderr))


trait Pfctl:
    """One `pfctl` run."""

    def run(mut self, program: String, args: List[String]) raises IoError -> Output:
        """Runs the program at `program` with `args`. Raises `IoError` when the program could not be started. A
        non-zero exit is an `Output`, not an error."""
        ...


struct _Streams(Movable):
    """The descriptors of one run: the null input and a pipe for each output."""

    var null: OwnedFd
    var out_pipe: Pipe
    var err_pipe: Pipe

    def __init__(out self, var null: OwnedFd, var out_pipe: Pipe, var err_pipe: Pipe):
        self.null = null^
        self.out_pipe = out_pipe^
        self.err_pipe = err_pipe^

    def close_child_ends(mut self):
        """Closes the descriptors the child has its own copies of: the null input and the write end of each pipe,
        so that a pipe reaches its end when the child closes its."""
        self.null = OwnedFd(Int32(-1))
        self.out_pipe.write_end = OwnedFd(Int32(-1))
        self.err_pipe.write_end = OwnedFd(Int32(-1))


def _open_streams(program: String) raises IoError -> _Streams:
    """The null input and the two pipes of a run of `program`."""
    try:
        var out_pipe = make_pipe()
        var err_pipe = make_pipe()
        var null = openat(at_cwd(), _NULL_DEVICE, OpenFlags.READ_ONLY)
        return _Streams(null^, out_pipe^, err_pipe^)
    except e:
        raise IoError(IoError.OTHER, "cannot start " + program + ": " + String(e))


def _failed_to_start(program: String, code: Int32) -> IoError:
    """The `IoError` for a program the supervisor could not start (`code` is the negative errno it answered)."""
    var errno = Int(-code)
    var kind = IoError.OTHER
    if errno == 2:
        kind = IoError.NOT_FOUND
    elif errno == 1 or errno == 13:
        kind = IoError.PERMISSION_DENIED
    return IoError(kind, "cannot start " + program + ": " + errno_text(errno))


struct SystemPfctl(Copyable, Movable, Pfctl):
    """The real `pfctl`: a program started with the arguments and no shell. It holds nothing; the program is the
    argument of `run`."""

    def __init__(out self):
        pass

    def run(mut self, program: String, args: List[String]) raises IoError -> Output:
        """Starts `program` with `args` (no shell, no PATH search) on a null input, reads both its streams to
        their end and waits for it. On macOS its privacy (TCC) responsibility is disclaimed. Raises `IoError`
        (`NOT_FOUND` for a program that is not there) when it cannot be started."""
        var spec = ChildSpec(program)
        for i in range(len(args)):
            spec.with_arg(args[i])
        var streams = _open_streams(program)
        var launch = Launch(
            ChildStdio(streams.null.raw(), streams.out_pipe.write_end.raw(), streams.err_pipe.write_end.raw())
        )
        comptime if CompilationTarget.is_macos():
            launch.set_disclaim_responsibility()
        var child = LaunchedChild()
        var pid = child.spawn(spec, launch)
        streams.close_child_ends()
        if pid < 0:
            raise _failed_to_start(program, pid)
        var reader = Supervisor()
        var drained = reader.drain_both(streams.out_pipe.read_end.raw(), streams.err_pipe.read_end.raw())
        # The read ends are passed by number: `streams` must outlive the drain, or they close under it.
        _ = streams^
        var info = child.wait_exit()
        var code = Optional[Int]()
        if info.exit_code >= 0:
            code = Optional[Int](Int(info.exit_code))
        return Output(code^, drained[0].copy(), drained[1].copy())
