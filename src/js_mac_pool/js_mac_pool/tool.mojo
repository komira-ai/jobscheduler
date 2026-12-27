# =============================================================================
# tool.mojo: the program of a run, and the directories it finds programs in.
#
# The port of crates/js-mac-pool/src/seatbelt/tool.rs. A bundle's tools are named by entrypoint (`@bundle/<name>`), and
# the entrypoints are paths under the trees of the run's own pins. `ToolPath` has one constructor for them, and it
# refuses what is not a regular file of a pinned tree. The tree is immutable and root-owned, so a check at this point is a
# check at `exec`.
#
# What differs from the Rust crate:
#   - The entrypoints are a `List[Entrypoint]` of names and paths (Rust: a `BTreeMap<String, PathBuf>`); the first of a
#     name is its path. The env of `check_path_dirs` is a `List[Param]`.
#   - `ToolError.unreadable` carries an `IoKind` (`NotFound`, `PermissionDenied`, `NotADirectory`, `Other`), written as
#     Rust's `{:?}` writes an `io::ErrorKind`.
#   - The paths are read with `lstat` and a `canonicalize` made of `lstat` and `readlink`.
# =============================================================================

from libc.path_calls import FileKind, FileStat

from ._fs import IoError, IoKind, canonicalize, stat_of
from ._text import debug_str, split_on
from .grant import PinnedTree
from .param import Param
from .path import AbsPath, PathError

comptime BUNDLE_PREFIX = "@bundle/"
"""What names a bundle's entrypoint as a program: `@bundle/<name>`."""

comptime _NOT_BUNDLE_REF: UInt8 = 0
comptime _NO_SUCH_ENTRYPOINT: UInt8 = 1
comptime _BAD_PATH: UInt8 = 2
comptime _UNPINNED_TREE: UInt8 = 3
comptime _UNREADABLE: UInt8 = 4
comptime _SYMLINK: UInt8 = 5
comptime _NOT_REGULAR: UInt8 = 6
comptime _LEAVES_TREE: UInt8 = 7
comptime _PATH_ENTRY_SYMLINK: UInt8 = 8
comptime _PATH_ENTRY_NOT_DIR: UInt8 = 9


struct ToolError(Copyable, Equatable, Movable, Writable):
    """Why a program or a `PATH` directory is refused. It writes the message of the Rust crate's `ToolError`."""

    var _kind: UInt8
    var _text: String
    var _path: Optional[PathError]
    var _io: IoKind

    def __init__(
        out self,
        *,
        _kind: UInt8,
        _text: String = String(),
        _path: Optional[PathError] = None,
        _io: IoKind = IoKind.Other,
    ):
        self._kind = _kind
        self._text = _text
        self._path = _path.copy()
        self._io = _io.copy()

    @staticmethod
    def not_bundle_ref(program: String) -> Self:
        """The program is not `@bundle/<name>`."""
        return Self(_kind=_NOT_BUNDLE_REF, _text=program)

    @staticmethod
    def no_such_entrypoint(name: String) -> Self:
        """The bundle has no entrypoint of that name."""
        return Self(_kind=_NO_SUCH_ENTRYPOINT, _text=name)

    @staticmethod
    def bad_path(error: PathError) -> Self:
        """A path is not an acceptable spelling."""
        return Self(_kind=_BAD_PATH, _path=Optional[PathError](error.copy()))

    @staticmethod
    def unpinned_tree(path: String) -> Self:
        """The entrypoint is not under any tree this run pinned."""
        return Self(_kind=_UNPINNED_TREE, _text=path)

    @staticmethod
    def unreadable(kind: IoKind) -> Self:
        """The path cannot be examined (it is missing, or unreadable)."""
        return Self(_kind=_UNREADABLE, _io=kind)

    @staticmethod
    def symlink() -> Self:
        """The entrypoint is a symbolic link; entrypoints are regular files."""
        return Self(_kind=_SYMLINK)

    @staticmethod
    def not_regular() -> Self:
        """The entrypoint is not a regular file."""
        return Self(_kind=_NOT_REGULAR)

    @staticmethod
    def leaves_tree() -> Self:
        """The entrypoint resolves to a place outside its tree."""
        return Self(_kind=_LEAVES_TREE)

    @staticmethod
    def path_entry_symlink(dir: String) -> Self:
        """A directory of `PATH` is a symbolic link; the directory it names is a path escape."""
        return Self(_kind=_PATH_ENTRY_SYMLINK, _text=dir)

    @staticmethod
    def path_entry_not_dir(dir: String) -> Self:
        """A directory of `PATH` is not a directory."""
        return Self(_kind=_PATH_ENTRY_NOT_DIR, _text=dir)

    def __eq__(self, other: Self) -> Bool:
        if self._kind != other._kind or self._text != other._text or self._io != other._io:
            return False
        if Bool(self._path) and Bool(other._path):
            return self._path.value() == other._path.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _NOT_BUNDLE_REF:
            writer.write("program ", debug_str(self._text), " is not an @bundle/ entrypoint")
        elif self._kind == _NO_SUCH_ENTRYPOINT:
            writer.write("the bundle has no entrypoint ", debug_str(self._text))
        elif self._kind == _BAD_PATH:
            writer.write("path is not accepted: ", self._path.value())
        elif self._kind == _UNPINNED_TREE:
            writer.write(self._text, " is not under a pinned tree")
        elif self._kind == _UNREADABLE:
            writer.write("cannot examine the path: ", self._io)
        elif self._kind == _SYMLINK:
            writer.write("the entrypoint is a symbolic link")
        elif self._kind == _NOT_REGULAR:
            writer.write("the entrypoint is not a regular file")
        elif self._kind == _LEAVES_TREE:
            writer.write("the entrypoint resolves outside its tree")
        elif self._kind == _PATH_ENTRY_SYMLINK:
            writer.write("PATH entry ", debug_str(self._text), " is a symbolic link")
        else:
            writer.write("PATH entry ", debug_str(self._text), " is not a directory")


struct Entrypoint(Copyable, Equatable, Movable):
    """One entrypoint of a materialised bundle: its name and the path it resolved to."""

    var name: String
    """The entrypoint's name."""
    var path: String
    """The path it resolved to."""

    def __init__(out self, name: String, path: String):
        self.name = name
        self.path = path

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ToolPath(Copyable, Equatable, Movable):
    """A program a run may start."""

    var _path: AbsPath

    def __init__(out self, *, _path: AbsPath):
        self._path = _path.copy()

    @staticmethod
    def from_entrypoint(
        program: String, entrypoints: List[Entrypoint], pinned: List[PinnedTree]
    ) raises ToolError -> Self:
        """The program named `program` (`@bundle/<name>`) among `entrypoints`, the resolved paths of a materialised
        bundle, which must be under one of the `pinned` trees: a regular file, not a link, that stays inside its tree
        once every link above it is resolved. Raises the `ToolError` of the first rule the program breaks."""
        if not program.startswith(BUNDLE_PREFIX):
            raise ToolError.not_bundle_ref(program)
        var name = String(program[byte = BUNDLE_PREFIX.byte_length() :])
        var found = Optional[String]()
        for i in range(len(entrypoints)):
            if entrypoints[i].name == name:
                found = Optional[String](entrypoints[i].path)
                break
        if not found:
            raise ToolError.no_such_entrypoint(name)
        var path: AbsPath
        try:
            path = AbsPath.parse(found.value())
        except e:
            raise ToolError.bad_path(e^)
        var tree = Optional[PinnedTree]()
        for i in range(len(pinned)):
            if path.starts_with(pinned[i].path()):
                tree = Optional[PinnedTree](pinned[i].copy())
                break
        if not tree:
            raise ToolError.unpinned_tree(path.as_str())
        var meta = _examine(path.as_str())
        if meta.kind == FileKind.SYMLINK:
            raise ToolError.symlink()
        if meta.kind != FileKind.REGULAR:
            raise ToolError.not_regular()
        # A link in a directory above the file can still lead out of the tree. A path that does not resolve is
        # outside, too.
        try:
            var file = canonicalize(path.as_str())
            var root = canonicalize(tree.value().path().as_str())
            if file == root or file.startswith(root + "/"):
                return Self(_path=path)
        except:
            pass
        raise ToolError.leaves_tree()

    def path(self) -> AbsPath:
        """The program's absolute path, for `Profile.argv`."""
        return self._path.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._path == other._path

    def __ne__(self, other: Self) -> Bool:
        return self._path != other._path


def _examine(path: String) raises ToolError -> FileStat:
    try:
        return stat_of(path)
    except e:
        raise ToolError.unreadable(e.kind.copy())


def check_path_dirs(env: List[Param]) raises ToolError:
    """Checks the directories of every `PATH` in `env`: each is an absolute path in normal form and a real directory
    (not a symbolic link, not a file). Raises the `ToolError` of the first directory that is not."""
    for i in range(len(env)):
        if env[i].name != "PATH":
            continue
        var dirs = split_on(env[i].value, 58)
        for k in range(len(dirs)):
            var dir = dirs[k]
            var path: AbsPath
            try:
                path = AbsPath.parse(dir)
            except e:
                raise ToolError.bad_path(e^)
            var meta = _examine(path.as_str())
            if meta.kind == FileKind.SYMLINK:
                raise ToolError.path_entry_symlink(dir)
            if meta.kind != FileKind.DIRECTORY:
                raise ToolError.path_entry_not_dir(dir)
