# =============================================================================
# ledger.mojo: the sidecar ledger: one small JSON file for each lease, in a
# private directory of the scratch directory, written before the lease is
# made, rewritten once the supervisor answered, removed after the lease is
# gone, and gone over by the start-up pass.
#
# The port of `Ledger` of `crates/js-agent/src/crun/ledger.rs`: `open`,
# `record`, `rewrite`, `forget`, `read`, `survey`, `discard` and `sweep`. The
# values are in ledger_types.mojo (re-exported here), the reading of a file in
# ledger_read.mojo.
#
# Durability is the Rust one: no write is synced, neither a file nor the
# directory (a sync of the scratch file system waits for every job's writes on
# it); a sidecar a host's stop left empty or cut short is the torn sidecar the
# pass removes with its lease. `record` writes `.<name>.tmp` (mode 0600) and
# links it to `<name>.json`, which fails when the sidecar exists and never
# replaces it; `rewrite` writes the same file and renames it over the sidecar.
# Both work through komira's `libc` (`openat`, `write_all_fd`,
# `link_create_only`, `renameat`, `unlinkat`), never `fsync`.
#
# Differences from Rust: the pass is given a `SweepHost` (its `judge` and
# `tear_down`) in place of two closures, and the host keeps the values it made
# for the leases it took over; `list_dir` of komira's `libc` refuses a
# directory holding a file whose name is not UTF-8, so `survey` fails with a
# `LedgerError` then (Rust reports the file `its name is not text` and goes
# on); `survey` takes the names in the byte order `list_dir` gives (Rust
# sorts them); the text of a failed system call is komira's
# (`<call>: <ERRNO NAME> (errno <n>)`), not the operating system's.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, fchmodat, mkdirat, openat, renameat, unlinkat
from libc.dir_walk import DirEntry, list_dir
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, LinkAnswer, link_create_only, lstat
from libc.sys_error import Errno, SysError
from std.os.path import isdir

from .ledger_read import body_of, debug_quote, is_leaf, parse_sidecar, torn_entry
from .ledger_types import (
    Booked,
    Entry,
    Failed,
    IoErrorKind,
    LEDGER_DIR,
    Left,
    LedgerError,
    LedgerIoError,
    MAX_BYTES,
    OLDEST,
    Phase,
    Read,
    ReadKind,
    Reason,
    ReasonKind,
    Removed,
    SUFFIX,
    Supervisor,
    Survey,
    SweepHost,
    SweepReport,
    TORN,
    VERSION,
)
from .names import NAME_PREFIX, agent_tag


def _join(base: String, name: String) -> String:
    """`base/name`, as `Path::join` makes it."""
    if base.endswith("/"):
        return base + name
    return base + "/" + name


def _make_dirs(path: String) raises:
    """Makes the directory `path` and the ones above it that are not there
    (mode 0777 less the umask), as `create_dir_all` does: a path that is a
    directory is made; a file in the way is an error."""
    if isdir(path):
        return
    var cut = path.rfind("/").or_else(-1)
    if cut > 0:
        _make_dirs(String(path[byte=0:cut]))
    try:
        _ = mkdirat(at_cwd(), path, 0o777)
    except e:
        raise Error(String(e))
    if not isdir(path):
        raise Error("File exists")


def _io_error(e: SysError) -> LedgerIoError:
    """The failed call `e` as the error of the ledger."""
    if e.errno == Errno.EEXIST:
        return LedgerIoError(IoErrorKind.ALREADY_EXISTS, String(e))
    return LedgerIoError(IoErrorKind.OTHER, String(e))


def _unlink(path: String) -> Bool:
    """Removes the file `path`; whether it could be (a missing file or a
    directory cannot)."""
    try:
        unlinkat(at_cwd(), path, False)
        return True
    except:
        return False


def _is_regular(path: String) -> Bool:
    """Whether `path` is a regular file and not a link."""
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.REGULAR
    except:
        return False


def _stage(tmp: String, body: List[UInt8]) -> Optional[LedgerIoError]:
    """Makes the new file `tmp` (mode 0600, and never over a file) hold
    `body`; the error when it could not."""
    var opened = Optional[OwnedFd]()
    try:
        var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE
        opened = Optional[OwnedFd](openat(at_cwd(), tmp, flags, 0o600))
    except e:
        return Optional[LedgerIoError](_io_error(e))
    var fd = opened.take()
    try:
        _ = write_all_fd(fd.raw(), Span(body), "a sidecar")
    except e:
        return Optional[LedgerIoError](LedgerIoError(IoErrorKind.OTHER, tmp + ": " + String(e)))
    _ = fd^
    return None


def _link(tmp: String, path: String) -> Optional[LedgerIoError]:
    """Gives the file `tmp` the second name `path`, which fails when that
    exists."""
    try:
        if link_create_only(tmp, path) == LinkAnswer.EXISTS:
            return Optional[LedgerIoError](LedgerIoError(IoErrorKind.ALREADY_EXISTS, path + ": File exists"))
    except e:
        return Optional[LedgerIoError](LedgerIoError(IoErrorKind.OTHER, String(e)))
    return None


def _rename(tmp: String, path: String) -> Optional[LedgerIoError]:
    """Renames the file `tmp` over `path`."""
    try:
        renameat(at_cwd(), tmp, at_cwd(), path)
    except e:
        return Optional[LedgerIoError](_io_error(e))
    return None


struct Ledger(Copyable, Movable):
    """The ledger of one agent. A copy names the same directory: a start made
    off the worker writes its sidecar through one."""

    var dir: String
    """The directory of the sidecars: `<scratch>/oci-labels`."""
    var agent: String
    """The id the agent registered under."""

    def __init__(out self, var dir: String, var agent: String):
        self.dir = dir^
        self.agent = agent^

    @staticmethod
    def open(scratch: String, agent: String) raises LedgerError -> Self:
        """The ledger of `agent` in `scratch`, its directory made `0700` if it
        is not there (and made so when it is).

        Raises:
            `LedgerError` naming the directory, when it could not be made (a
            file is in the way) or its mode could not be set.
        """
        var dir = _join(scratch, String(LEDGER_DIR))
        try:
            _make_dirs(dir)
        except e:
            raise LedgerError(dir.copy(), String(e))
        try:
            fchmodat(at_cwd(), dir, 0o700)
        except e:
            raise LedgerError(dir.copy(), String(e))
        return Self(dir^, agent.copy())

    def _path_of(self, name: String) raises LedgerIoError -> String:
        """The file of the sidecar of the lease `name`."""
        if is_leaf(name):
            return _join(self.dir, name + String(SUFFIX))
        raise LedgerIoError(IoErrorKind.INVALID_INPUT, debug_quote(name) + " is not a lease name")

    def _tmp_of(self, name: String) -> String:
        """The file the sidecar of `name` is written in before it is put in
        place."""
        return _join(self.dir, "." + name + ".tmp")

    def record(self, entry: Entry) raises LedgerIoError:
        """Writes `entry`, whole or not at all, and never over a sidecar that is
        there.

        Raises:
            `LedgerIoError`: `INVALID_INPUT` when the name is not a lease's,
            `ALREADY_EXISTS` when a sidecar of that name exists (it stays as
            it was), `OTHER` when the write failed.
        """
        var path = self._path_of(entry.name)
        var tmp = self._tmp_of(entry.name)
        var body = entry.to_json()
        # A file a dead process left under this name is nobody's; one that
        # stays makes the exclusive create fail.
        _ = _unlink(tmp)
        var failed = _stage(tmp, body)
        if not failed:
            failed = _link(tmp, path)
        _ = _unlink(tmp)
        if failed:
            raise failed.take()

    def rewrite(self, entry: Entry) raises LedgerIoError:
        """Replaces the sidecar of `entry.name` with `entry`, whole or not at
        all: a new file is written and renamed over the old one.

        Raises:
            `LedgerIoError` when the name is not a lease's or the write
            failed (the old sidecar is then as it was).
        """
        var path = self._path_of(entry.name)
        var tmp = self._tmp_of(entry.name)
        var body = entry.to_json()
        _ = _unlink(tmp)
        var failed = _stage(tmp, body)
        if not failed:
            failed = _rename(tmp, path)
        # A file that was not renamed over is nobody's.
        if failed:
            _ = _unlink(tmp)
            raise failed.take()

    def forget(self, name: String) raises LedgerIoError:
        """Removes the sidecar of `name`; one that is not there is removed
        already.

        Raises:
            `LedgerIoError` when the name is not a lease's or the file could
            not be removed (a directory is in its place).
        """
        var path = self._path_of(name)
        try:
            unlinkat(at_cwd(), path, False)
        except e:
            if e.errno == Errno.ENOENT:
                return
            raise _io_error(e)

    def read(self, name: String) -> Optional[Read]:
        """Reads the sidecar of the lease `name`; none if there is no file of
        that name (a link that points nowhere is a file of that name, and
        malformed)."""
        var path = String()
        try:
            path = self._path_of(name)
        except e:
            return Optional[Read](Read.malformed(e.message))
        try:
            if not lstat(path):
                return None
        except:
            return None
        return Optional[Read](self._load(name, path))

    def _load(self, stem: String, path: String) -> Read:
        """Reads the file `path`, which must be the sidecar of the lease
        `stem`, and says whose it is."""
        var body = List[UInt8]()
        try:
            body = body_of(path)
        except e:
            return Read.malformed(e.message)
        var torn = torn_entry(self.agent, stem, body)
        if torn:
            return Read.torn(torn.take())
        try:
            var entry = parse_sidecar(stem, body)
            if entry.agent == self.agent:
                return Read.mine(entry^)
            return Read.foreign(entry^)
        except e:
            return Read.malformed(e.message)

    def survey(self) raises LedgerError -> Survey:
        """Every file of the ledger: this agent's sidecars by name, and what is
        left alone. The temporary files of this agent (a regular
        `.<lease name>.tmp`) are removed and not reported.

        Raises:
            `LedgerError` when the directory could not be listed.
        """
        var listed = List[DirEntry]()
        try:
            listed = list_dir(self.dir)
        except e:
            raise LedgerError(self.dir.copy(), String(e))
        var found = Survey()
        var temp = "." + String(NAME_PREFIX) + agent_tag(self.agent) + "-"
        for i in range(len(listed)):
            var name = listed[i].path.copy()
            var path = _join(self.dir, name)
            # A file this agent was writing when its process died; the lease it
            # was for was not made (the sidecar is written first), so nothing
            # names it.
            if name.startswith(temp) and name.endswith(".tmp"):
                var rest = String(name[byte=1 : name.byte_length() - 4])
                if is_leaf(rest) and _is_regular(path):
                    _ = _unlink(path)
                    continue
            var stem = String()
            if name.endswith(String(SUFFIX)):
                stem = String(name[byte=0 : name.byte_length() - SUFFIX.byte_length()])
            if not is_leaf(stem):
                found.left.append(Left.malformed(path, "it is not the sidecar of a lease"))
                continue
            var read = self._load(stem, path)
            if read.kind == ReadKind.MINE:
                found.mine.append(read.entry.take())
            elif read.kind == ReadKind.TORN:
                found.torn.append(read.entry.take())
            elif read.kind == ReadKind.FOREIGN:
                found.left.append(Left.foreign(path, read.entry.value().agent))
            else:
                found.left.append(Left.malformed(path, read.why))
        return found^

    def discard[H: SweepHost](self, entry: Entry, mut host: H) -> Optional[String]:
        """Removes the lease of `entry` with `host.tear_down` (which removes
        what the lease made) and then its sidecar. The sidecar stays when
        `tear_down` fails. The text of what failed, or none."""
        var why = host.tear_down(entry)
        if why:
            return why
        try:
            self.forget(entry.name)
        except e:
            return Optional[String]("remove the sidecar: " + e.message)
        return None

    def _settle[
        H: SweepHost
    ](self, entry: Entry, var reason: Optional[Reason], mut host: H, mut report: SweepReport):
        """What the pass does with one lease: keeps it (no reason) or removes
        it with its sidecar and reports that, or reports that it could not."""
        if not reason:
            report.adopted.append(entry.run_id.copy())
            return
        var why = self.discard(entry, host)
        if why:
            report.failed.append(Failed(entry.run_id.copy(), entry.name.copy(), why.take()))
        else:
            report.removed.append(Removed(entry.run_id.copy(), entry.name.copy(), entry.labels.copy(), reason.take()))

    def sweep[H: SweepHost](self, mut host: H) raises LedgerError -> SweepReport:
        """Goes over every lease of this agent that the ledger records:
        `host.judge` says whether the lease is taken over (the host keeps the
        value it makes) or why it is not, and the lease that is not is
        removed with `host.tear_down` and then its sidecar. The sidecar of a
        lease that cannot be removed stays. A torn sidecar is not judged: its
        lease is removed, for the reason `TORN`. The torn ones come first,
        then the judged ones, each in file-name order; `judge` is called
        between the removals.

        Raises:
            `LedgerError` when the ledger could not be listed.
        """
        var found = self.survey()
        var report = SweepReport()
        report.left = found.left.copy()
        for i in range(len(found.torn)):
            var torn = Optional[Reason](Reason.inconsistent(String(TORN)))
            self._settle(found.torn[i], torn^, host, report)
        for i in range(len(found.mine)):
            var judged = host.judge(found.mine[i])
            self._settle(found.mine[i], judged^, host, report)
        return report^
