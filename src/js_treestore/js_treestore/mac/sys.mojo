# =============================================================================
# sys.mojo: the Darwin calls of the sealer and the start checks, on komira's
# `macos_sys`.
#
# The port of crates/js-treestore/src/mac/sys.rs and of the `Fchflags` and
# `Clonefile` of seal.rs. Nothing here declares a system call: `macos_sys`
# makes them, and on a system that is not Darwin every one answers ENOSYS, which
# `MacOps` and `SysctlLevel` raise as the refusal that names the call. So the
# package builds everywhere; it works only on a Mac.
#
# Differences from the Rust code:
#   - `MacOps` is `Fchflags` and `Clonefile` in one value (see seal.mojo).
#   - `sync` is `barrier_fsync`: the data is written and later writes of the
#     drive are ordered after it, which is what the record after the tree needs;
#     Rust's `F_FULLFSYNC` also flushes the drive's cache, and komira has no call
#     that does (it is the fallback `barrier_fsync` takes on a file system that
#     refuses the barrier).
#   - There is no real `VolumeReader`: komira has no `statfs` that answers the
#     type name, mount flags and id. `start_checks` takes the reader.
#   - `StartError` is one struct: `volume` or `securelevel` is set.
# =============================================================================

from macos_sys import (
    FileFlags,
    MacSysError,
    barrier_fsync,
    change_fd_flags,
    clone_at,
    clone_fd_at,
    has_acl,
    remove_acl_at,
    sysctl_int,
)
from libc.at_calls import at_cwd

from ..sealer import SealError
from .read import ReadError
from .seal import IMMUTABLE, SealOps
from .securelevel import LevelReader, SecurelevelError, check_securelevel
from .volume import VolumeError, VolumeReader, check_volumes


struct MacOps(SealOps):
    """The Darwin side of a `FlagSealer`: `fchflags`, ACLs, `clonefile`, and the
    sync, through `macos_sys`."""

    def __init__(out self):
        pass

    def set_flags(mut self, fd: Int32, flags: UInt32) raises SealError:
        """Sets the user flags of `fd` to exactly `flags`: none, or
        `IMMUTABLE`."""
        if flags != 0 and flags != IMMUTABLE:
            raise SealError(
                "user flags " + String(flags) + " are not ones this sealer sets"
            )
        var set = FileFlags.NONE
        var clear = FileFlags.IMMUTABLE | FileFlags.APPEND
        if flags == IMMUTABLE:
            set = FileFlags.IMMUTABLE
            clear = FileFlags.APPEND
        try:
            change_fd_flags(fd, set, clear)
            return
        except e:
            raise SealError(String(e))

    def has_acl(mut self, fd: Int32) raises SealError -> Bool:
        try:
            return has_acl(fd)
        except e:
            raise SealError(String(e))

    def clear_acl(mut self, dir: Int32, name: String) raises SealError:
        try:
            remove_acl_at(dir, name)
            return
        except e:
            raise SealError(String(e))

    def sync(mut self, fd: Int32) raises SealError:
        try:
            _ = barrier_fsync(fd)
            return
        except e:
            raise SealError(String(e))

    def clone_dir(mut self, src: String, dst_dir: Int32, name: String) raises SealError:
        try:
            clone_at(at_cwd(), src, dst_dir, name)
            return
        except e:
            raise SealError(String(e))

    def clone_file(mut self, src: Int32, dst_dir: Int32, name: String) raises SealError:
        try:
            clone_fd_at(src, dst_dir, name)
            return
        except e:
            raise SealError(String(e))


struct SysctlLevel(LevelReader):
    """`kern.securelevel`, read with `sysctl_int`."""

    def __init__(out self):
        pass

    def read(mut self) raises ReadError -> Int64:
        try:
            return sysctl_int("kern.securelevel")
        except e:
            raise ReadError(String(e))


struct StartError(Copyable, Movable, Writable):
    """The start checks failed: `volume` or `securelevel` holds the failure
    that stopped them. It writes that failure."""

    var volume: Optional[VolumeError]
    """The volume check that failed."""
    var securelevel: Optional[SecurelevelError]
    """The securelevel check that failed."""

    def __init__(
        out self,
        var volume: Optional[VolumeError] = None,
        var securelevel: Optional[SecurelevelError] = None,
    ):
        self.volume = volume^
        self.securelevel = securelevel^

    def write_to(self, mut writer: Some[Writer]):
        if self.volume:
            writer.write(self.volume.value())
        elif self.securelevel:
            writer.write(self.securelevel.value())


def start_checks[R: VolumeReader](
    store: String, scratch: String, mut volumes: R
) raises StartError:
    """Runs the checks the store makes before it starts, against the real
    system: the volumes of `store` and `scratch` (read by `volumes`), then the
    securelevel. Raises the first check that fails."""
    try:
        check_volumes(store, scratch, volumes)
    except e:
        raise StartError(volume=Optional[VolumeError](e^))
    var level = SysctlLevel()
    try:
        check_securelevel(level)
        return
    except e:
        raise StartError(securelevel=Optional[SecurelevelError](e^))
