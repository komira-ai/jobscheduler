# =============================================================================
# grant.mojo: the read grants of the allow model, as proof objects, and the fixed files of each kind.
#
# The port of crates/js-mac-pool/src/seatbelt/grant.rs.
#
# What differs from the Rust crate:
#   - `ReadGrant` is one struct with a constructor for each of its three cases (`tree`, `xcode`, `kind`).
#   - `kind_rules` answers a `List[MatchRule]` (Rust: a slice of `(Match, &str)` pairs).
#   - `PinnedTree.new` takes the store root as an `AbsPath` and raises `PathError`.
# =============================================================================

from js_bundle import DiffId, ReadGrantKind, tree_path

from .path import AbsPath, PathError
from .xcode import HostXcode


struct PinnedTree(Copyable, Comparable, Equatable, Movable):
    """One tree of the store a run may read: its diff id and its directory, made together so a grant names a tree and
    no other path. Trees order by diff id, then path."""

    var _diff_id: DiffId
    var _path: AbsPath

    def __init__(out self, *, _diff_id: DiffId, _path: AbsPath):
        self._diff_id = _diff_id.copy()
        self._path = _path.copy()

    @staticmethod
    def new(store_root: AbsPath, diff_id: DiffId) raises PathError -> Self:
        """The tree `diff_id` of the store at `store_root`: `<store_root>/v1/objects/trees/<hex>`, which must be an
        acceptable path."""
        var path = AbsPath.parse(tree_path(store_root.as_str(), diff_id))
        return Self(_diff_id=diff_id, _path=path)

    def diff_id(self) -> DiffId:
        """The diff id."""
        return self._diff_id.copy()

    def path(self) -> AbsPath:
        """The tree's directory."""
        return self._path.copy()

    def _cmp(self, other: Self) -> Int:
        if self._diff_id < other._diff_id:
            return -1
        if self._diff_id > other._diff_id:
            return 1
        if self._path < other._path:
            return -1
        if self._path > other._path:
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0


comptime _TREE: UInt8 = 0
comptime _XCODE: UInt8 = 1
comptime _KIND: UInt8 = 2


struct ReadGrant(Copyable, Equatable, Movable):
    """One read grant of the allow model; each is a proof object, never a path: a pinned tree, a ready Xcode, or a
    kind with fixed files."""

    var _tag: UInt8
    var _tree: Optional[PinnedTree]
    var _xcode: Optional[HostXcode]
    var _kind: Optional[ReadGrantKind]

    def __init__(
        out self,
        *,
        _tag: UInt8,
        _tree: Optional[PinnedTree] = None,
        _xcode: Optional[HostXcode] = None,
        _kind: Optional[ReadGrantKind] = None,
    ):
        self._tag = _tag
        self._tree = _tree.copy()
        self._xcode = _xcode.copy()
        self._kind = _kind.copy()

    @staticmethod
    def tree(tree: PinnedTree) -> Self:
        """A pinned tree of the store."""
        return Self(_tag=_TREE, _tree=Optional[PinnedTree](tree.copy()))

    @staticmethod
    def xcode(xcode: HostXcode) -> Self:
        """A ready Xcode."""
        return Self(_tag=_XCODE, _xcode=Optional[HostXcode](xcode.copy()))

    @staticmethod
    def kind(kind: ReadGrantKind) -> Self:
        """A kind of read with fixed files."""
        return Self(_tag=_KIND, _kind=Optional[ReadGrantKind](kind))

    def is_tree(self) -> Bool:
        """Whether this grants a tree."""
        return self._tag == _TREE

    def is_xcode(self) -> Bool:
        """Whether this grants an Xcode."""
        return self._tag == _XCODE

    def as_tree(self) -> PinnedTree:
        """The tree of a tree grant."""
        return self._tree.value().copy()

    def as_xcode(self) -> HostXcode:
        """The Xcode of an Xcode grant."""
        return self._xcode.value().copy()

    def as_kind(self) -> ReadGrantKind:
        """The kind of a kind grant."""
        return self._kind.value()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _TREE:
            return self._tree.value() == other._tree.value()
        if self._tag == _XCODE:
            return self._xcode.value() == other._xcode.value()
        return self._kind.value() == other._kind.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Match(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """How a rule matches a path: the path itself (`Literal`) or the whole tree below it (`Subpath`)."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Literal = Match(_v=0)
    """The path itself."""
    comptime Subpath = Match(_v=1)
    """The path and everything below it."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct MatchRule(Copyable, Equatable, Movable):
    """A path and how a profile rule matches it."""

    var how: Match
    """How the rule matches."""
    var path: String
    """The path."""

    def __init__(out self, how: Match, path: String):
        self.how = how.copy()
        self.path = path

    def __eq__(self, other: Self) -> Bool:
        return self.how == other.how and self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def filter(self) -> String:
        """The rule as a Seatbelt filter: `(literal "<path>")` or `(subpath "<path>")`."""
        if self.how == Match.Literal:
            return '(literal "' + self.path + '")'
        return '(subpath "' + self.path + '")'


def kind_rules(kind: ReadGrantKind) -> List[MatchRule]:
    """The fixed files of `kind`, as Seatbelt rules. `SysctlInfo` has none: it is a sysctl, not a file."""
    var out = List[MatchRule]()
    if kind == ReadGrantKind.SystemCerts:
        out.append(MatchRule(Match.Subpath, "/private/etc/ssl"))
        out.append(MatchRule(Match.Subpath, "/System/Library/Security"))
    elif kind == ReadGrantKind.Timezone:
        out.append(MatchRule(Match.Literal, "/private/etc/localtime"))
        out.append(MatchRule(Match.Subpath, "/usr/share/zoneinfo"))
    elif kind == ReadGrantKind.ResolverConfig:
        out.append(MatchRule(Match.Literal, "/private/etc/resolv.conf"))
        out.append(MatchRule(Match.Literal, "/private/var/run/resolv.conf"))
    elif kind == ReadGrantKind.Locale:
        out.append(MatchRule(Match.Subpath, "/usr/share/locale"))
    return out^


def xcode_support() -> List[MatchRule]:
    """What an Xcode's read grant adds to the app: the preferences file of `xcodebuild`."""
    var out = List[MatchRule]()
    out.append(MatchRule(Match.Literal, "/Library/Preferences/com.apple.dt.Xcode.plist"))
    return out^


def _directory_wide() -> List[String]:
    var out = List[String]()
    out.append("")
    out.append("/System")
    out.append("/System/Volumes/Data")
    out.append("/Library")
    out.append("/Library/Apple")
    out.append("/Library/Preferences")
    out.append("/Users")
    out.append("/Users/Shared")
    out.append("/Volumes")
    out.append("/opt")
    out.append("/opt/homebrew")
    out.append("/private")
    out.append("/private/etc")
    out.append("/private/tmp")
    out.append("/private/var")
    out.append("/private/var/db")
    out.append("/private/var/tmp")
    return out^


def is_directory_wide(path: String) -> Bool:
    """Whether `path` (trailing `/` ignored) is one of the directories that must never be granted as a subpath: the
    root, `/System`, the users' and volumes' roots and the like."""
    var bytes = path.as_bytes()
    var end = len(bytes)
    while end > 0 and bytes[end - 1] == 47:
        end -= 1
    var trimmed = String(unsafe_from_utf8=bytes[:end])
    var wide = _directory_wide()
    for i in range(len(wide)):
        if wide[i] == trimmed:
            return True
    return False
