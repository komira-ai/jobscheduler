# =============================================================================
# tree.mojo: removing a directory tree of a lease: without following a link,
# without recursion, and without going into another file system.
#
# The port of `remove_tree` of `crates/js-contain/src/remove.rs`, which the
# agent's runtime removes a lease's directory and its job's temporary
# directory with.
#
# Differences from the Rust:
# - The walk lists each directory with komira's `list_dir` (which reports what
#   each entry is without following a link) instead of holding a descriptor
#   for each open directory, and removes what it has listed by path. A
#   directory is entered only when it is on the file system of the tree's
#   root (the same device number); the Rust compares mount ids, which also
#   tell a bind mount of the same file system, so a bind mount left in a
#   lease directory is walked into here where the Rust refuses it.
# - The walk is a loop over two lists on the heap (the directories to list
#   and the directories listed), as the Rust one is a loop over frames, so a
#   tree a few thousand levels deep does not run the stack out.
# - A failure is a `TreeError` with the text `<what> <path>: <why>` (komira's
#   libc names the errno); `not_found` says that the tree's own root is not
#   there, which the runtime's callers treat as removed.
# =============================================================================

from libc.at_calls import at_cwd, unlinkat
from libc.dir_walk import DirEntry, list_dir
from libc.path_calls import FileKind, FileStat, lstat
from libc.sys_error import Errno


struct TreeError(Copyable, Movable, Writable):
    """Why a tree was not removed."""

    var not_found: Bool
    """Whether the root of the tree is not there."""
    var busy: Bool
    """Whether a directory below the root is on another file system, which the
    walk does not enter."""
    var message: String
    """The text of the failure."""

    def __init__(out self, not_found: Bool, busy: Bool, var message: String):
        self.not_found = not_found
        self.busy = busy
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _unlink(path: String, directory: Bool) raises TreeError:
    """Removes one entry; one that is gone is removed."""
    try:
        unlinkat(at_cwd(), path, directory)
    except e:
        if e.errno != Errno.ENOENT:
            raise TreeError(False, False, String(e))


def remove_tree(root: String) raises TreeError:
    """Removes the directory `root` and everything in it, at any depth. An
    entry that is gone by the time the walk reaches it is removed already.

    Raises:
        `TreeError`: `not_found` when `root` is not there, `busy` for a
        directory on another file system (it and what is below it stay),
        otherwise the first call that failed.
    """
    var found = Optional[FileStat]()
    try:
        found = lstat(root)
    except e:
        raise TreeError(False, False, "remove " + root + ": " + String(e))
    if not found:
        raise TreeError(True, False, "remove " + root + ": No such file or directory")
    var stat = found.value()
    if stat.kind != FileKind.DIRECTORY:
        raise TreeError(False, False, "remove " + root + ": not a directory")
    var device = stat.device
    var pending = List[String]()
    pending.append(root.copy())
    var listed = List[String]()
    while len(pending) > 0:
        var dir = pending.pop()
        var entries = List[DirEntry]()
        var gone = False
        try:
            entries = list_dir(dir)
        except e:
            if "ENOENT" in String(e) and dir != root:
                gone = True
            else:
                raise TreeError(False, False, "list " + dir + ": " + String(e))
        if gone:
            continue
        listed.append(dir.copy())
        for i in range(len(entries)):
            var path = dir + "/" + entries[i].path
            if entries[i].stat.kind == FileKind.DIRECTORY:
                if entries[i].stat.device != device:
                    raise TreeError(
                        False,
                        True,
                        path + ": is another file system: the removal does not cross into it",
                    )
                pending.append(path^)
            else:
                _unlink(path, False)
    # Each directory was listed after the one that holds it: the last listed
    # is the deepest, and removed first.
    while len(listed) > 0:
        var dir = listed.pop()
        _unlink(dir, True)

