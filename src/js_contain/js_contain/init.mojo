# =============================================================================
# init.mojo: putting the container's init (and the daemon's own binary) on the
# node for `crun` to execute, and the init's report file.
#
# The port of `publish` of `crates/js-contain/src/oci/install.rs`, of
# `install`, `install_bytes`, `report_path` and `create_report` of
# `oci/init.rs`, and of `install_daemon` of `oci/helper.rs`. The init itself
# (`init/init.rs`, static) stays Rust: it is built by Buck2 and the caller
# hands this module its bytes, so no init is written, replaced or embedded
# here.
#
# A program is written to a staged name in `<scratch>/oci-bin`, made 0755 and
# renamed into place, so that a reader sees the old program or the new one and
# never a partial one, and the container's user (whose ids are not the
# daemon's) may execute it.
#
# Differences from the Rust:
# - The Rust writes on a thread that has left the process's shared descriptor
#   table (`unshare(CLONE_FILES)`), so that a `fork` by another thread while
#   the staged file is open cannot leave a copy of the write descriptor in a
#   child, which would make `exec` of the installed file fail with `ETXTBSY`.
#   komira has no `CLONE_FILES` and this package starts no thread: the install
#   runs once, at the agent's start, before it starts any process, and must not
#   run beside a spawn. The Rust tests of that capability (`a_refused_own_table
#   ..`, `a_thread_that_cannot_be_made..`, `install_with_a_forked_child..`) are
#   not ported for that reason; the error paths of the rest are.
# - The staged name is `.<name>-<pid>` with the process id given by the caller
#   (`owner_pid`): no call of this package reads the process table.
# - A panic in the writer has no counterpart: a writer that fails raises
#   (`a_write_that_fails_keeps_the_installed_program_and_no_staged_file`).
# - The errors read `<path>: <errno text>` with komira's libc text
#   (`No such file or directory (errno 2)`); the Rust has `(os error 2)`.
# - The empty init is refused with the Rust words, before anything is made.
# =============================================================================

from std.os import makedirs

from libc.at_calls import OpenFlags, at_cwd, fchmodat, openat, renameat, unlinkat
from libc.errno_text import errno_text
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.sys_error import SysError

# Where the container sees the init unless the caller says otherwise.
comptime DEFAULT_DEST: String = "/dev/js-init"
# The directory of the scratch directory the programs are installed in.
comptime INSTALL_DIR: String = "oci-bin"
# The name the init is installed as.
comptime INIT_NAME: String = "js-init"
# The name the daemon's copy is installed as.
comptime DAEMON_NAME: String = "daemon"
# The words of the refusal to install an init that is not there.
comptime NO_INIT_TEXT: String = (
    "this build has no container init: containers run on Linux only"
)


struct InstallErrorKind(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why an install or a report file failed: `NO_INIT`, the bytes of the init
    are empty (a build that runs no containers); `IO`, a directory or a file
    could not be made, written, changed or renamed."""

    var _v: Int32

    comptime NO_INIT = InstallErrorKind(0)
    comptime IO = InstallErrorKind(1)

    def __init__(out self, v: Int32):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the kind."""
        if self._v == 0:
            writer.write("NO_INIT")
        else:
            writer.write("IO")


struct InstallError(Copyable, Movable, Writable):
    """An install or a report file that failed: `kind` says which way, and
    `message` what the Rust says (`<path>: <why>`). It writes its message."""

    var kind: InstallErrorKind
    var message: String

    def __init__(out self, kind: InstallErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _os(path: String, e: SysError) -> InstallError:
    return InstallError(
        InstallErrorKind.IO, path + ": " + errno_text(Int(e.code))
    )


def report_path(lease: String) -> String:
    """The file in a lease directory the init writes why the program could not
    be started to (its standard input: the container's other processes cannot
    reach it): `<lease>/init-report`."""
    return lease + "/init-report"


def create_report(lease: String) raises InstallError -> OwnedFd:
    """Makes the report file of the lease in `lease`, empty (an old one is
    truncated), open for writing, for the init to write to.

    Raises:
        `InstallError` (`IO`): `<lease>/init-report: <why>` (the lease
        directory is not there).
    """
    var path = report_path(lease)
    try:
        return openat(
            at_cwd(),
            path,
            OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE,
            0o666,
        )
    except e:
        raise _os(path, e)


trait Fill(Deinitable, Movable):
    """What writes a program into its staged file: the seam a test makes fail."""

    def fill(mut self, fd: Int32) raises InstallError:
        """Writes the program to the descriptor `fd`, open for writing."""
        ...


struct BytesFill(Fill, Movable):
    """Writes the bytes it holds."""

    var bytes: List[UInt8]

    def __init__(out self, var bytes: List[UInt8]):
        self.bytes = bytes^

    def fill(mut self, fd: Int32) raises InstallError:
        """Writes every byte."""
        try:
            _ = write_all_fd(fd, Span(self.bytes), "the staged program")
        except e:
            raise InstallError(
                InstallErrorKind.IO, "write the staged program: " + String(e)
            )


struct CopyFill(Fill, Movable):
    """Writes the bytes of the file `source`."""

    var source: String

    def __init__(out self, var source: String):
        self.source = source^

    def fill(mut self, fd: Int32) raises InstallError:
        """Reads `source` and writes it; an unreadable source fails with the
        open's words."""
        var bytes = List[UInt8]()
        try:
            with open(self.source, "r") as f:
                bytes = f.read_bytes()
        except e:
            raise InstallError(
                InstallErrorKind.IO, self.source + ": " + String(e)
            )
        try:
            _ = write_all_fd(fd, Span(bytes), "the staged program")
        except e:
            raise InstallError(
                InstallErrorKind.IO, "write the staged program: " + String(e)
            )


def _write_staged[F: Fill](staged: String, mut filler: F) raises InstallError:
    """Makes the staged file (truncating one that is there), has `filler` write
    it, and closes it."""
    var fd: OwnedFd
    try:
        fd = openat(
            at_cwd(),
            staged,
            OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE,
            0o666,
        )
    except e:
        raise _os(staged, e)
    filler.fill(fd.raw())
    _ = fd^


def _stage[
    F: Fill
](staged: String, target: String, mut filler: F) raises InstallError:
    """Writes the staged file, makes it executable and renames it to `target`."""
    _write_staged(staged, filler)
    try:
        fchmodat(at_cwd(), staged, 0o755)
    except e:
        raise _os(staged, e)
    try:
        renameat(at_cwd(), staged, at_cwd(), target)
    except e:
        raise _os(target, e)


def publish[
    F: Fill
](
    scratch: String, name: String, owner_pid: Int, mut filler: F
) raises InstallError -> String:
    """Installs the program `filler` writes as `<scratch>/oci-bin/<name>`
    (mode 0755, replaced atomically) and returns that path. The directory is
    made (and made 0755, a directory already there too), the program written to
    `.<name>-<owner_pid>` in it, made executable and renamed. A failure after
    the directory leaves the installed program as it was and removes the staged
    file as far as it can be; the error is the one that stopped the install,
    never the removal's.

    Raises:
        `InstallError` (`IO`): the directory or the staged file could not be
        made, `filler` failed, or the staged file could not be made executable
        or renamed.
    """
    var dir = scratch + "/" + INSTALL_DIR
    try:
        makedirs(dir, exist_ok=True)
    except e:
        raise InstallError(InstallErrorKind.IO, dir + ": " + String(e))
    try:
        fchmodat(at_cwd(), dir, 0o755)
    except e:
        raise _os(dir, e)
    var staged = dir + "/." + name + "-" + String(owner_pid)
    var target = dir + "/" + name
    var failure = Optional[InstallError]()
    try:
        _stage(staged, target, filler)
    except e:
        failure = Optional[InstallError](e.copy())
    if failure:
        try:
            unlinkat(at_cwd(), staged, False)
        except:
            pass  # Only the error that stopped the install is reported.
        raise failure.take()
    return target


def install_init(
    scratch: String, var bytes: List[UInt8], owner_pid: Int
) raises InstallError -> String:
    """Writes the container's init, the static program `bytes` (built by
    Buck2, given by the caller), into `<scratch>/oci-bin/js-init` (mode 0755,
    replaced atomically) and returns that path.

    Raises:
        `InstallError`: `NO_INIT` (`this build has no container init:
        containers run on Linux only`) for empty bytes, before anything is
        made; `IO` as `publish`.
    """
    if len(bytes) == 0:
        raise InstallError(InstallErrorKind.NO_INIT, NO_INIT_TEXT)
    var filler = BytesFill(bytes^)
    return publish(scratch, INIT_NAME, owner_pid, filler)


def install_daemon(
    scratch: String, daemon: String, owner_pid: Int
) raises InstallError -> String:
    """Copies the daemon's own binary `daemon` into
    `<scratch>/oci-bin/daemon` (mode 0755, replaced atomically) and returns
    that path: the program the supervisor is started as. A source that cannot
    be read installs nothing (the directory is still made).

    Raises:
        `InstallError` (`IO`): as `publish`.
    """
    var filler = CopyFill(daemon.copy())
    return publish(scratch, DAEMON_NAME, owner_pid, filler)
