# =============================================================================
# first_launch_state.mojo: the state file of the first-launch runner: what a
# later `--teardown-only` needs to find the instance again.
#
# The port of `first_launch/state.rs` of the Rust crate js-provider-lambdalabs.
# Plain `key=value` lines, written owner-only. It is written before the launch
# is sent (with no instance yet) and again when the launch answers, so a crash
# at any point leaves enough to look for the instance: its acquire id. Each
# step ends with a sync of the directory that holds the file, so that the
# record of a live instance survives a crash right after the step. The file
# itself is synced with `fdatasync` (its data and size are what a reader
# needs).
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat, renameat, unlinkat
from libc.fd_calls import fdatasync
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.posix_io import fsync_dir
from libc.sys_error import Errno, SysError

from js_elastic import AcquireId, HostRef

from .first_launch_args import parse_u64
from .model import InstanceId


trait DirSync:
    """Makes the directory entries of a directory durable. The runner takes
    this as a seam so that a test can count the calls."""

    def sync_dir(self, dir: String) raises:
        """Makes the directory entries of `dir` durable. Raises when the
        directory cannot be opened or synced."""
        ...


def sync_dir(dir: String) raises:
    """Makes the directory entries of `dir` durable. Raises when the directory
    cannot be opened or synced."""
    fsync_dir(dir)


struct RealSync(DirSync, Copyable, Movable):
    """The directory sync of a real file system."""

    def __init__(out self):
        pass

    def sync_dir(self, dir: String) raises:
        """Makes the directory entries of `dir` durable."""
        sync_dir(dir)


def parent_of(path: String) -> String:
    """The directory that holds `path`; the current directory for a bare file
    name."""
    var bytes = path.as_bytes()
    var at = -1
    for i in range(len(bytes)):
        if bytes[i] == 0x2F:
            at = i
    if at < 0:
        return String(".")
    if at == 0:
        return String("/")
    return String(path[byte=0:at])


struct StateError(Copyable, Movable, Writable):
    """Why a state file could not be used: `Io` (the path and the reason) or
    `Format` (the file is not one of this runner's)."""

    # 0 Io, 1 Format.
    var kind: Int
    var path: String
    var why: String

    def __init__(out self, kind: Int, var path: String, var why: String):
        self.kind = kind
        self.path = path^
        self.why = why^

    @staticmethod
    def Io(var path: String, var why: String) -> Self:
        """The file could not be read, written or synced."""
        return Self(0, path^, why^)

    @staticmethod
    def Format(var path: String) -> Self:
        """The file is not a state file of this runner."""
        return Self(1, path^, String())

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<path>: <why>` or `<path>: is not a state file of this
        runner`."""
        if self.kind == 0:
            writer.write(self.path, ": ", self.why)
        else:
            writer.write(self.path, ": is not a state file of this runner")


def _why(error: SysError) -> String:
    """The kind of a failed call in the words of Rust's `io::ErrorKind`."""
    if error.errno == Errno.ENOENT:
        return String("entity not found")
    if error.errno == Errno.EEXIST:
        return String("entity already exists")
    if error.errno == Errno.EACCES or error.errno == Errno.EPERM:
        return String("permission denied")
    if error.errno == Errno.ENOTDIR:
        return String("not a directory")
    return String("other error")


@fieldwise_init
struct State(Copyable, Movable):
    """A state file's content."""

    # The acquire id of the launch.
    var acquire: AcquireId
    # Seconds since the Unix epoch when the launch was sent.
    var launched_unix: UInt64
    var key_name: String
    var instance_type: String
    var region: String
    var price_cents_per_hour: UInt64
    # The instances the launch answered with; empty until it does.
    var instances: List[HostRef]

    def text(self) -> String:
        """The lines of the file."""
        var ids = String()
        for i in range(len(self.instances)):
            if i > 0:
                ids += ","
            ids += self.instances[i].as_str()
        return String(
            "first-launch-state=1\nacquire=",
            self.acquire.as_str(),
            "\nlaunched_unix=",
            self.launched_unix,
            "\nkey_name=",
            self.key_name,
            "\ninstance_type=",
            self.instance_type,
            "\nregion=",
            self.region,
            "\nprice_cents_per_hour=",
            self.price_cents_per_hour,
            "\ninstances=",
            ids,
            "\n",
        )

    def create[S: DirSync](self, path: String, sync: S) raises StateError:
        """Creates `path`, which must not exist, and syncs its directory."""
        _write_new(path, self.text())
        _sync(path, sync)

    def replace[S: DirSync](self, path: String, sync: S) raises StateError:
        """Replaces the content of `path` in one step: a staging file next to
        it, made new (any stale one removed first) and owner-only, renamed over
        `path`, then the directory synced."""
        var staging = path + ".new"
        try:
            unlinkat(at_cwd(), staging, False)
        except:
            pass
        _write_new(staging, self.text())
        try:
            renameat(at_cwd(), staging, at_cwd(), path)
        except why:
            raise StateError.Io(path, _why(why))
        _sync(path, sync)

    @staticmethod
    def read(path: String) raises StateError -> State:
        """Reads `path`. Raises `StateError.Io` when it cannot be read and
        `StateError.Format` when it is not a state file of this runner."""
        var text = String()
        try:
            # Opened first through `openat`, so that the failure names its kind in
            # the words of `io::ErrorKind` as the writers do.
            _ = openat(at_cwd(), path, OpenFlags.READ_ONLY, 0)
        except why:
            raise StateError.Io(path, _why(why))
        try:
            with open(path, "r") as file:
                text = file.read()
        except why:
            raise StateError.Io(path, String(why))
        var lines = List[String]()
        for line in text.split("\n"):
            # `lines()` of Rust drops the `\r` of a `\r\n`.
            lines.append(String(line.removesuffix("\r")))
        if len(lines) > 0 and lines[len(lines) - 1] == "":
            _ = lines.pop()
        if len(lines) == 0 or lines[0] != "first-launch-state=1":
            raise StateError.Format(path)
        var acquire_text = _field(path, lines, 1, "acquire")
        var acquire: AcquireId
        try:
            acquire = AcquireId.new(acquire_text)
        except:
            raise StateError.Format(path)
        var launched = parse_u64(_field(path, lines, 2, "launched_unix"))
        var key_name = _field(path, lines, 3, "key_name")
        var instance_type = _field(path, lines, 4, "instance_type")
        var region = _field(path, lines, 5, "region")
        var price = parse_u64(_field(path, lines, 6, "price_cents_per_hour"))
        var ids = _field(path, lines, 7, "instances")
        if not launched or not price:
            raise StateError.Format(path)
        var instances = List[HostRef]()
        for id in ids.split(","):
            if id.byte_length() == 0:
                continue
            try:
                instances.append(InstanceId.new(String(id)).host_ref())
            except:
                raise StateError.Format(path)
        return State(
            acquire=acquire^,
            launched_unix=launched.value(),
            key_name=key_name^,
            instance_type=instance_type^,
            region=region^,
            price_cents_per_hour=price.value(),
            instances=instances^,
        )


def _field(path: String, lines: List[String], index: Int, key: String) raises StateError -> String:
    """The value of the line `index`, which must be `key=value`."""
    if index >= len(lines):
        raise StateError.Format(path)
    var line = lines[index]
    var at = line.find("=").or_else(-1)
    if at < 0 or String(line[byte=0:at]) != key:
        raise StateError.Format(path)
    return String(line[byte = at + 1 :])


def _sync[S: DirSync](path: String, sync: S) raises StateError:
    """Syncs the directory of the state file `path`."""
    try:
        sync.sync_dir(parent_of(path))
    except why:
        raise StateError.Io(path, String(why))


def _open_new(path: String) raises StateError -> OwnedFd:
    try:
        return openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, 0o600)
    except why:
        raise StateError.Io(path, _why(why))


def _write_new(path: String, text: String) raises StateError:
    """Writes `text` to `path`, a file that must not exist, owner-only from its
    first instant, and syncs its data."""
    var fd = _open_new(path)
    try:
        _ = write_all_fd(fd.raw(), text.as_bytes(), "state file")
        fdatasync(fd.raw())
    except why:
        raise StateError.Io(path, String(why))
    # The descriptor stays open until the calls above have run.
    _ = fd^
