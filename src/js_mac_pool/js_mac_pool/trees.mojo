# =============================================================================
# trees.mojo: the trees a job reads on the mount of the store.
#
# The port of crates/js-mac-pool/src/seatbelt/trees.rs.
#
# What differs from the Rust crate: `TreesError` is one struct with a constructor for each case, and `MountTrees`
# keeps its trees as a sorted list of distinct paths (Rust's `BTreeSet`). `root` and `trees` are public (Mojo has no
# crate-private visibility).
# =============================================================================

from .bounds import MAX_LISTED
from .path import AbsPath, sorted_unique_paths

comptime _NOT_BELOW: UInt8 = 0
comptime _IS_ROOT: UInt8 = 1
comptime _TOO_MANY: UInt8 = 2


struct TreesError(Copyable, Equatable, Movable, Writable):
    """Why a tree list is refused. It writes the message of the Rust crate's `TreesError`."""

    var _kind: UInt8
    var _tree: String
    var _root: String

    def __init__(out self, *, _kind: UInt8, _tree: String = String(), _root: String = String()):
        self._kind = _kind
        self._tree = _tree
        self._root = _root

    @staticmethod
    def not_below(tree: String, root: String) -> Self:
        """The tree is not below the mount root."""
        return Self(_kind=_NOT_BELOW, _tree=tree, _root=root)

    @staticmethod
    def is_root(tree: String) -> Self:
        """The tree is the mount root itself."""
        return Self(_kind=_IS_ROOT, _tree=tree)

    @staticmethod
    def too_many() -> Self:
        """More than `MAX_LISTED` trees."""
        return Self(_kind=_TOO_MANY)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._tree == other._tree and self._root == other._root

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _NOT_BELOW:
            writer.write("the tree ", self._tree, " is not below the mount root ", self._root)
        elif self._kind == _IS_ROOT:
            writer.write("the tree ", self._tree, " is the mount root itself")
        else:
            writer.write("too many trees")


struct MountTrees(Copyable, Equatable, Movable):
    """The trees of a job on the mount of the store: a mount root and the trees below it, sorted, each once."""

    var _root: AbsPath
    var _trees: List[AbsPath]

    def __init__(out self, *, _root: AbsPath, _trees: List[AbsPath]):
        self._root = _root.copy()
        self._trees = _trees.copy()

    @staticmethod
    def new(root: AbsPath, trees: List[AbsPath]) raises TreesError -> Self:
        """The trees under `root`; refused when one is `root` or not below it (the first such, in the order given),
        or when more than `MAX_LISTED` distinct trees are given."""
        for i in range(len(trees)):
            if trees[i] == root:
                raise TreesError.is_root(trees[i].as_str())
            if not trees[i].starts_with(root):
                raise TreesError.not_below(trees[i].as_str(), root.as_str())
        var set = sorted_unique_paths(trees.copy())
        if len(set) > MAX_LISTED:
            raise TreesError.too_many()
        return Self(_root=root, _trees=set)

    def root(self) -> AbsPath:
        """The mount root."""
        return self._root.copy()

    def trees(self) -> List[AbsPath]:
        """The trees, sorted."""
        return self._trees.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._root == other._root and self._trees == other._trees

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
