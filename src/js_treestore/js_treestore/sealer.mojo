# =============================================================================
# sealer.mojo: sealing: making an extracted stage a read-only tree, and undoing
# it for deletion.
#
# The port of crates/js-treestore/src/sealer.rs.
#
# Differences from the Rust code:
#   - `Owner` holds plain `UInt32` ids, not rustix's `Uid` and `Gid`;
#     `Owner.root()` is 0:0 and `Owner.caller()` reads `geteuid` and `getegid`
#     of komira's `libc`.
#   - The paths are `String`s.
#   - `SealError` has no `From` conversions; the code that fails builds the
#     message.
#   - The trait has no `Send + Sync` bound: the store is used by one thread.
# =============================================================================

from libc.process_calls import getegid, geteuid


@fieldwise_init
struct Sealed(Copyable, Equatable, Movable):
    """What sealing a stage found."""

    var bytes: UInt64
    """The bytes the tree takes on the volume."""

    def __eq__(self, other: Self) -> Bool:
        return self.bytes == other.bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Owner(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A user and group that own a tree."""

    var _uid: UInt32
    var _gid: UInt32

    def __init__(out self, *, _uid: UInt32, _gid: UInt32):
        self._uid = _uid
        self._gid = _gid

    @staticmethod
    def new(uid: UInt32, gid: UInt32) -> Optional[Owner]:
        """The user and group with these ids; `None` for `UInt32.MAX`, which
        `chown` reads as "leave as it is"."""
        if uid == UInt32.MAX or gid == UInt32.MAX:
            return None
        return Owner(_uid=uid, _gid=gid)

    @staticmethod
    def root() -> Owner:
        """`root:wheel`, for the sealer that runs as root."""
        return Owner(_uid=0, _gid=0)

    @staticmethod
    def caller() -> Owner:
        """The caller's own user and group, for a sealer that does not run as
        root."""
        return Owner(_uid=geteuid(), _gid=getegid())

    def ids(self) -> Tuple[UInt32, UInt32]:
        """The user and group ids."""
        return (self._uid, self._gid)

    def uid(self) -> UInt32:
        """The user id."""
        return self._uid

    def gid(self) -> UInt32:
        """The group id."""
        return self._gid

    def __eq__(self, other: Self) -> Bool:
        return self._uid == other._uid and self._gid == other._gid

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct SealError(Copyable, Equatable, Movable, Writable):
    """The sealer failed. It writes its message."""

    var message: String
    """Why."""

    def __init__(out self, var message: String):
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait Sealer(Deinitable, Movable):
    """The platform's way to make a tree immutable. The macOS sealer (root,
    `uchg`) is `js_treestore.mac.FlagSealer`; the tests use a fake."""

    def seal(mut self, stage: String) raises SealError -> Sealed:
        """Re-checks the stage, normalises owner and modes, makes it
        immutable.

        Durability: it returns only after the tree's file data and its
        directories have been synced to disk. The store writes the tree's
        record after this and after syncing `trees/` for the rename, so a
        record that survives a power loss never sits beside a tree with missing
        data. The extractor does not sync.

        Raises when the stage breaks a rule or a call fails."""
        ...

    def unseal_for_delete(mut self, tree: String) raises SealError:
        """Clears immutability on a tree, or on a stage that was sealed in
        part, and on everything under it, so that it can be deleted. Called on
        a tree after it was moved to `trash/`, and before a second try to move
        it when the first move was refused (the move of an immutable directory
        fails on some systems). It must be safe to call again, and on a tree
        that is not sealed. A file with another hard link is not unflagged (its
        inode may not be the tree's) and is reported. If the second move is
        refused too, the store calls `seal` on the tree where it stands, so
        `seal` must accept a tree in place.

        Raises when a call fails."""
        ...

    def clone_writable(mut self, src: String, dst: String, owner: Owner) raises SealError:
        """Makes `dst`, a copy of the sealed tree or file `src` that `owner`
        can write and that shares its data blocks with `src` where the
        platform allows. `dst` must not exist and must have a parent directory
        that does. A link at `src` is refused, not followed. Directories end
        `0700`, files `0700` if they were executable and `0600` otherwise, all
        owned by `owner` and with no immutable flag or access control list;
        `src` is not changed.

        The copy is complete before it returns. If it fails after `dst` was
        made, `dst` is removed again (the error says so if that fails too).

        Raises when `src` is not a directory or regular file, the tree holds an
        entry the sealer does not admit (a hard link, a device or pipe, nesting
        past the depth limit), or a call fails."""
        ...
