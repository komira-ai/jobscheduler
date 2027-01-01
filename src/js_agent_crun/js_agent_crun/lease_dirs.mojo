# =============================================================================
# lease_dirs.mojo: the directories of a lease: where they are, who owns each, how a
# new one is made (`0755` whatever the umask is) and how one the lifecycle made
# beside the run's own is taken.
#
# The port of `crates/js-agent/src/crun/dirs.rs` (`make_dir`, `take_dir`,
# `take_empty_dir`, `tmp_dir_beside`, `remove_tmp_beside`, `legacy_lease`,
# `TMP_PREFIX`, `TMP_PLACES` as `tmp_places`) and of `LeaseDirs` with `Oci::lease_dirs`
# (`crates/js-contain/src/oci/lease.rs`, `mod.rs`).
#
# Differences from the Rust:
# - `take_dir` checks that the directory is empty and that the run's own
#   directory can be opened; the project id check (`project_of`) is the disk
#   quota's, a later step, and with no quota both directories are in no
#   project, which the Rust counts as the same project. The names a layered
#   file system assembles in the directory first (`ASSEMBLED`) are not
#   allowed: this step has no job file system, so the directory must hold
#   nothing.
# - A path is a `String`, and a failure is a `DirError` with the text
#   `<path>: <reason>` where komira's libc names the errno.
# =============================================================================

from libc.at_calls import MkdirAnswer, OpenFlags, at_cwd, mkdirat, openat
from libc.dir_walk import list_dir
from libc.file_calls import fchmod

from .paths import join_path, parent_of
from .tree import TreeError, remove_tree

comptime LEASE_PREFIX: StaticString = ".lease-"
"""What the directory of a lease that sits beside the runs' own starts with."""
comptime TMP_PREFIX: StaticString = ".tmp-"
"""What the name of a job's temporary directory starts with: `.tmp-<lease
name>`, beside the lease's directory."""
comptime WRITABLE_DIR: StaticString = "rw"
"""The directory of a lease that holds the writable directories."""
comptime HOME_NAME: StaticString = "home"
"""The writable directory behind the job's home directory."""
comptime DIR_MODE: Int = 0o755
"""The mode of every directory of a lease."""


struct DirError(Copyable, Movable, Writable):
    """Why a directory of a lease was not made or taken."""

    var message: String
    """The text: `<path>: <reason>`."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


@fieldwise_init
struct TmpPlace(Copyable, Movable):
    """One directory of a job's temporary directory and where the container
    sees it."""

    var name: String
    """The directory's name in the temporary directory."""
    var target: String
    """Where the container sees it."""


def tmp_places() -> List[TmpPlace]:
    """The directories of a job's temporary directory: one bound at `/tmp`,
    one at `/var/tmp`, both under the one bound of the temporary directory."""
    var out = List[TmpPlace]()
    out.append(TmpPlace("tmp", "/tmp"))
    out.append(TmpPlace("var-tmp", "/var/tmp"))
    return out^


struct Owner(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Who a directory of a lease is given to."""

    var _v: Int

    comptime JOB = Owner(0)
    """The job user: the account `crun` runs as, which writes the lease's
    state and log."""
    comptime CONTAINER = Owner(1)
    """The job's own id in the container, which the job writes as."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


@fieldwise_init
struct ToMake(Copyable, Movable):
    """A directory a lease makes and who it is given to."""

    var path: String
    """The directory."""
    var owner: Owner
    """Whom it is given to."""


struct LeaseDirs(Copyable, Equatable, Movable, Writable):
    """The directories of one lease, none made."""

    var dir: String
    """The lease directory, named by the container."""
    var root: String
    """The input root, the overlay's lower layer."""
    var upper: String
    """The overlay's upper layer."""
    var work: String
    """The overlay's work directory."""
    var home: String
    """The directory behind the job's home directory."""

    def __init__(
        out self,
        var dir: String,
        var root: String,
        var upper: String,
        var work: String,
        var home: String,
    ):
        self.dir = dir^
        self.root = root^
        self.upper = upper^
        self.work = work^
        self.home = home^

    def to_make(self) -> List[ToMake]:
        """Every directory to make, parents first, each `0755`, with its
        owner."""
        var writable = self.dir + "/" + String(WRITABLE_DIR)
        var out = List[ToMake]()
        out.append(ToMake(self.dir.copy(), Owner.JOB))
        out.append(ToMake(self.root.copy(), Owner.CONTAINER))
        out.append(ToMake(self.upper.copy(), Owner.CONTAINER))
        out.append(ToMake(self.work.copy(), Owner.CONTAINER))
        out.append(ToMake(writable^, Owner.JOB))
        out.append(ToMake(self.home.copy(), Owner.CONTAINER))
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.dir == other.dir
            and self.root == other.root
            and self.upper == other.upper
            and self.work == other.work
            and self.home == other.home
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the lease directory."""
        writer.write(self.dir)


def lease_dir_of(scratch: String, leases_in: Optional[String], name: String) -> String:
    """The directory of the lease `name`: `<leases_in>/.lease-<name>` when
    the leases are kept beside the runs', else `<scratch>/<name>`."""
    if leases_in:
        return leases_in.value() + "/" + String(LEASE_PREFIX) + name
    return scratch + "/" + name


def lease_dirs(scratch: String, leases_in: Optional[String], name: String) -> LeaseDirs:
    """The directories of the lease `name`, none made."""
    var dir = lease_dir_of(scratch, leases_in, name)
    return LeaseDirs(
        dir.copy(),
        dir + "/root",
        dir + "/upper",
        dir + "/work",
        dir + "/" + String(WRITABLE_DIR) + "/" + String(HOME_NAME),
    )


def tmp_dir_beside(lease_dir: String, name: String) -> String:
    """The job's temporary directory of the lease `name` whose directory is
    `lease_dir`: beside the lease's directory."""
    var leaf = String(TMP_PREFIX) + name
    var above = parent_of(lease_dir)
    if not above:
        return join_path(lease_dir, leaf)
    if above.value().byte_length() == 0:
        return leaf^
    return join_path(above.value(), leaf)


def legacy_lease(store: String, name: String) -> Optional[String]:
    """The directory an older agent made the lease `name` in, `<store>/<name>`,
    only when `name` is one plain path part (not empty, not `.` or `..`, no
    `/`): a name that is more could reach outside the store."""
    if name.byte_length() == 0 or name == "." or name == "..":
        return None
    for byte in name.as_bytes():
        if byte == 47:
            return None
    return Optional[String](store + "/" + name)


def _set_mode(path: String) raises DirError:
    """Sets the mode of the directory `path` to `0755` by the descriptor of
    what was opened, never through a link."""
    try:
        var fd = openat(
            at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.DIRECTORY
        )
        fchmod(fd.raw(), DIR_MODE)
        _ = fd^
    except e:
        raise DirError(String(e))


def make_dir(path: String) raises DirError:
    """Makes the new directory `path` (its parent must be there and the name
    must be free) with the mode `0755` whatever the umask is.

    Raises:
        `DirError`: the name is taken, the parent is not there, or the mode
        could not be set.
    """
    var answer = MkdirAnswer.MADE
    try:
        answer = mkdirat(at_cwd(), path, DIR_MODE)
    except e:
        raise DirError(String(e))
    if answer == MkdirAnswer.EXISTS:
        raise DirError("mkdirat: " + path + ": File exists")
    _set_mode(path)


def _listing(path: String) raises DirError -> List[String]:
    """The names in the directory `path`, listed through a descriptor that
    was opened without following a link."""
    try:
        var fd = openat(
            at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.DIRECTORY
        )
        var entries = list_dir("/proc/self/fd/" + String(Int(fd.raw())))
        var names = List[String]()
        for i in range(len(entries)):
            names.append(entries[i].path.copy())
        _ = fd^
        return names^
    except e:
        raise DirError(String(e))


def _open_directory(path: String) raises DirError:
    """Checks that `path` opens as a directory, not through a link."""
    try:
        var fd = openat(
            at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.DIRECTORY
        )
        _ = fd^
    except e:
        raise DirError(String(e))


def take_dir(dir: String, reference: String) raises DirError:
    """Takes the directory `dir` the lifecycle made for the run whose scratch
    directory is `reference` and sets its mode to `0755`. It must be there, be
    a directory (not a link) and hold nothing, and `reference` must be there
    as a directory too (the run's project is the disk quota's, a later
    step): otherwise it is refused and nothing is changed.

    Raises:
        `DirError`: the open failed, the directory holds something
        (`<dir> holds more than the writable layers of the run's file
        system`), or the mode could not be set.
    """
    var names = _listing(dir)
    _open_directory(reference)
    if len(names) > 0:
        raise DirError(dir + " holds more than the writable layers of the run's file system")
    _set_mode(dir)


def take_empty_dir(dir: String) raises DirError:
    """Takes the job's temporary directory `dir` the lifecycle made for the
    run and sets its mode to `0755`: it must be there and be a directory (not
    a link) that holds nothing.

    Raises:
        `DirError`: the open failed, the directory is not empty (`<dir> is not
        empty`), or the mode could not be set.
    """
    var names = _listing(dir)
    if len(names) > 0:
        raise DirError(dir + " is not empty")
    _set_mode(dir)


def remove_tmp_beside(lease_dir: String, name: String) raises DirError:
    """Removes the job's temporary directory of the lease `name` whose
    directory is `lease_dir`, with everything in it; one that is not there is
    not an error."""
    try:
        remove_tree(tmp_dir_beside(lease_dir, name))
    except e:
        if not e.not_found:
            raise DirError(e.message.copy())
