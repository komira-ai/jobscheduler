# =============================================================================
# volume.mojo: the store volume checks, over the facts `statfs` gives.
#
# The port of crates/js-treestore/src/mac/volume.rs. The facts are what the
# `VolumeReader` the caller gives answers; komira's `libc` has no `statfs` that
# answers the file system's type name, mount flags and id, so there is no real
# reader here (Rust's `statfs_facts`).
#
# Differences from the Rust code: `VolumeFacts.fsid` is two `Int32` fields,
# `fsid0` and `fsid1`; `VolumeError` is one struct with a kind.
# =============================================================================

from .read import ReadError

comptime MNT_NOEXEC: UInt32 = 0x4
"""`MNT_NOEXEC`: no program on the volume can run."""
comptime MNT_IGNORE_OWNERSHIP: UInt32 = 0x0020_0000
"""`MNT_IGNORE_OWNERSHIP`: the volume takes no notice of file owners, so
root-owned sealing and the separation of users mean nothing on it."""


@fieldwise_init
struct VolumeFacts(Copyable, Equatable, Movable):
    """What `statfs` says about a volume."""

    var fs_type: String
    """The file system type name (`f_fstypename`)."""
    var flags: UInt32
    """The mount flags (`f_flags`)."""
    var fsid0: Int32
    """The first half of the volume's identity (`f_fsid`)."""
    var fsid1: Int32
    """The second half of the volume's identity."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.fs_type == other.fs_type
            and self.flags == other.flags
            and self.fsid0 == other.fsid0
            and self.fsid1 == other.fsid1
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct VolumeError(Copyable, Equatable, Movable, Writable):
    """A volume is not fit to hold the store. `kind` says why; `what` names
    the volume (`store` or `scratch`) where one is meant."""

    comptime NOT_APFS: UInt8 = 0
    """The volume is not APFS (`fs_type` says what it is)."""
    comptime IGNORES_OWNERSHIP: UInt8 = 1
    """The volume is mounted ignoring ownership."""
    comptime NO_EXEC: UInt8 = 2
    """The volume is mounted noexec."""
    comptime DIFFERENT_VOLUMES: UInt8 = 3
    """The store and the scratch root are not on one volume."""
    comptime READ: UInt8 = 4
    """A volume could not be read (`message` says why)."""

    var kind: UInt8
    var what: String
    var fs_type: String
    var message: String

    def __init__(
        out self,
        kind: UInt8,
        what: String = "",
        fs_type: String = "",
        message: String = "",
    ):
        self.kind = kind
        self.what = what
        self.fs_type = fs_type
        self.message = message

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.what == other.what
            and self.fs_type == other.fs_type
            and self.message == other.message
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_APFS:
            writer.write(self.what, " volume is ", self.fs_type, ", not apfs")
        elif self.kind == Self.IGNORES_OWNERSHIP:
            writer.write(self.what, " volume is mounted ignoring ownership")
        elif self.kind == Self.NO_EXEC:
            writer.write(self.what, " volume is mounted noexec")
        elif self.kind == Self.DIFFERENT_VOLUMES:
            writer.write("the store and the scratch root are on different volumes")
        else:
            writer.write("cannot read the ", self.what, " volume: ", self.message)


trait VolumeReader(Deinitable, Movable):
    """Reads the facts of the volume that holds a path."""

    def facts(mut self, path: String) raises ReadError -> VolumeFacts:
        """`statfs` of `path`."""
        ...


def _facts_of[R: VolumeReader](
    path: String, what: String, mut reader: R
) raises VolumeError -> VolumeFacts:
    try:
        return reader.facts(path)
    except e:
        raise VolumeError(VolumeError.READ, what=what, message=e.message)


def check_volumes[R: VolumeReader](
    store: String, scratch: String, mut reader: R
) raises VolumeError:
    """Checks that the store's volume is APFS, mounted with ownership honoured
    and not noexec, and that the scratch root is on the same volume. Raises the
    first check that fails."""
    var on_store = _facts_of(store, "store", reader)
    if on_store.fs_type != "apfs":
        raise VolumeError(
            VolumeError.NOT_APFS, what="store", fs_type=on_store.fs_type
        )
    if on_store.flags & MNT_IGNORE_OWNERSHIP != 0:
        raise VolumeError(VolumeError.IGNORES_OWNERSHIP, what="store")
    if on_store.flags & MNT_NOEXEC != 0:
        raise VolumeError(VolumeError.NO_EXEC, what="store")
    var on_scratch = _facts_of(scratch, "scratch", reader)
    if on_scratch.fsid0 != on_store.fsid0 or on_scratch.fsid1 != on_store.fsid1:
        raise VolumeError(VolumeError.DIFFERENT_VOLUMES)
