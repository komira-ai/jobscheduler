# =============================================================================
# tree.mojo: the path rules of a layer and the in-memory model of its tree.
#
# The port of crates/js-bundle/src/tree.rs: the length and depth constants,
# `NameDefect`, `check_path` and `check_target`, and the model: `EntryDefect`,
# `LinkDefect`, `TreeRefusal`, `show`, `Node` and `Tree` with its symlink
# walker.
#
# Both the packer and the extractor run every entry through the same
# functions, so a layer the packer writes is a layer the extractor admits and
# the other way round. The model holds the path of every entry and what it is
# (directory, file, symlink with its target); it knows nothing of any file
# system.
#
# What differs from the Rust crate:
#   - `NameDefect` is a struct of constants with a message, not an enum with
#     `thiserror`; `String(defect)` is the Rust `to_string()`.
#   - The checks take a `Span[UInt8]` and return the checked text as a
#     `String`, or raise `NameDefect`. Rust's `from_utf8` check is kept: bytes
#     that are not UTF-8 are `ForbiddenByte` before any other rule is tried.
#   - `Tree` keeps its paths in sorted lists searched by bisection where Rust
#     has a `BTreeMap` and a `BTreeSet`. An entry that sorts after every
#     earlier one (the order the packer writes) is an append; any other costs
#     a shift of the entries after it.
#   - The paths a refusal shows are stored as given and quoted by the message
#     (Rust's `{path:?}`), where `show` makes the text a refusal is built
#     from out of bytes.
# =============================================================================

from ._debug import debug_quoted
from ._text import lossy

# The longest whole relative path, in bytes (64 components of 255 bytes would
# overrun `PATH_MAX` and break every path-based consumer).
comptime MAX_PATH_BYTES: Int = 512
# The longest component of a path, in bytes.
comptime MAX_COMPONENT_BYTES: Int = 255
# The most components in a path.
comptime MAX_DEPTH: Int = 64
# The longest symlink target, in bytes.
comptime MAX_TARGET_BYTES: Int = 1024
# The default cap on the bytes the model of a tree may hold: 256 MiB, a thousand times
# the model of the largest layer the first bundles hold.
comptime DEFAULT_MODEL_BYTES: UInt64 = 1 << 28
# The most symlinks followed in resolving one target.
comptime MAX_HOPS: Int = 8
# The walker's fixed budget of resolution steps (one per path component followed), before
# the per-link share. The packer's own output stays far below the whole budget: a link
# takes a handful of steps, the budget gives 64 per link.
comptime WALK_BASE_STEPS: UInt64 = 65_536
# The steps the walker budget adds for each symlink.
comptime WALK_STEPS_PER_LINK: UInt64 = 64
# What the model costs per entry besides its text, charged to the cap: an estimate of the
# string headers and tree nodes an entry takes, so that many entries with short names
# cannot grow memory far past the cap.
comptime MODEL_ENTRY_OVERHEAD: UInt64 = 192
# The most bytes of a path an error shows.
comptime MAX_SHOWN: Int = 128

# Names that APFS tools treat specially, refused at the tree root in any letter
# case: the volume that a tree is unpacked onto creates them itself.
def _root_reserved() -> List[StaticString]:
    return [
        ".fseventsd",
        ".Spotlight-V100",
        ".Trashes",
        ".DocumentRevisions-V100",
        ".TemporaryItems",
        ".metadata_never_index",
    ]


struct NameDefect(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a path or a symlink target is refused. Writes the message the Rust
    error has, such as `is empty`."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # There is nothing in it.
    comptime Empty = NameDefect(_v=0)
    # It starts at the file-system root.
    comptime Absolute = NameDefect(_v=1)
    # A byte is outside `0x21..=0x7e` (this includes NUL, spaces, control bytes,
    # `0x7f` and every byte of a non-ASCII or non-UTF-8 name).
    comptime ForbiddenByte = NameDefect(_v=2)
    # Two separators in a row, or one at the end.
    comptime EmptyComponent = NameDefect(_v=3)
    # A path component is `.` or `..`.
    comptime DotComponent = NameDefect(_v=4)
    # A component is over 255 bytes.
    comptime ComponentTooLong = NameDefect(_v=5)
    # A component starts with `._` (an AppleDouble file).
    comptime AppleDouble = NameDefect(_v=6)
    # The path is over 512 bytes, or the target over 1024.
    comptime TooLong = NameDefect(_v=7)
    # The path has more than 64 components.
    comptime TooDeep = NameDefect(_v=8)
    # The first component is a name the volume reserves.
    comptime RootReserved = NameDefect(_v=9)

    def message(self) -> StaticString:
        """The message of the defect."""
        if self == Self.Empty:
            return "is empty"
        elif self == Self.Absolute:
            return "is absolute"
        elif self == Self.ForbiddenByte:
            return "has a byte outside 0x21..=0x7e"
        elif self == Self.EmptyComponent:
            return "has an empty component"
        elif self == Self.DotComponent:
            return "has a `.` or `..` component"
        elif self == Self.ComponentTooLong:
            return "has a component over 255 bytes"
        elif self == Self.AppleDouble:
            return "has a component that starts with `._`"
        elif self == Self.TooLong:
            return "is over its length cap"
        elif self == Self.TooDeep:
            return "is deeper than 64 components"
        return "names an entry the volume reserves at the tree root"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message())


def _is_utf8(bytes: Span[UInt8, _]) -> Bool:
    """Whether `bytes` is well-formed UTF-8, as Rust's `str::from_utf8`
    judges it: no overlong form, no surrogate, nothing above U+10FFFF."""
    var n = len(bytes)
    var i = 0
    while i < n:
        var b = bytes[i]
        if b < UInt8(0x80):
            i += 1
            continue
        var need = 0
        var low = UInt8(0x80)
        var high = UInt8(0xBF)
        if b >= UInt8(0xC2) and b <= UInt8(0xDF):
            need = 1
        elif b >= UInt8(0xE0) and b <= UInt8(0xEF):
            need = 2
            if b == UInt8(0xE0):
                low = UInt8(0xA0)
            elif b == UInt8(0xED):
                high = UInt8(0x9F)
        elif b >= UInt8(0xF0) and b <= UInt8(0xF4):
            need = 3
            if b == UInt8(0xF0):
                low = UInt8(0x90)
            elif b == UInt8(0xF4):
                high = UInt8(0x8F)
        else:
            return False
        if i + need >= n:
            return False
        if bytes[i + 1] < low or bytes[i + 1] > high:
            return False
        for k in range(2, need + 1):
            var c = bytes[i + k]
            if c < UInt8(0x80) or c > UInt8(0xBF):
                return False
        i += need + 1
    return True


def _printable(bytes: Span[UInt8, _]) -> Bool:
    """Whether every byte is in `0x21..=0x7e`."""
    for b in bytes:
        if b < UInt8(0x21) or b > UInt8(0x7E):
            return False
    return True


def _lower(b: UInt8) -> UInt8:
    if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
        return b + 32
    return b


def _reserved(first: Span[UInt8, _]) -> Bool:
    """Whether `first` is a reserved root name, in any ASCII letter case."""
    var names = _root_reserved()
    for k in range(len(names)):
        var name = names[k].as_bytes()
        if len(name) != len(first):
            continue
        var same = True
        for i in range(len(name)):
            if _lower(name[i]) != _lower(first[i]):
                same = False
                break
        if same:
            return True
    return False


def check_path(path: Span[UInt8, _]) raises NameDefect -> String:
    """Checks an entry path and returns it as text.

    A path is relative, at most 512 bytes and 64 components, with no empty
    component, no `.` or `..`, no component over 255 bytes or starting with
    `._`, every byte in `0x21..=0x7e` (so no space, control byte, `0x7f` or
    non-ASCII byte, which includes every non-UTF-8 name), and none of the names
    APFS tools treat specially as its first component. Raises the first rule
    the path breaks."""
    if not _is_utf8(path):
        raise NameDefect.ForbiddenByte
    var n = len(path)
    if n == 0:
        raise NameDefect.Empty
    if path[0] == UInt8(ord("/")):
        raise NameDefect.Absolute
    if n > MAX_PATH_BYTES:
        raise NameDefect.TooLong
    if not _printable(path):
        raise NameDefect.ForbiddenByte
    var slashes = 0
    for b in path:
        if b == UInt8(ord("/")):
            slashes += 1
    if slashes + 1 > MAX_DEPTH:
        raise NameDefect.TooDeep
    var start = 0
    var first_end = -1
    for end in range(n + 1):
        if end < n and path[end] != UInt8(ord("/")):
            continue
        if first_end < 0:
            first_end = end
        var part = path[start:end]
        var plen = end - start
        if plen == 0:
            raise NameDefect.EmptyComponent
        if (plen == 1 and part[0] == UInt8(ord("."))) or (
            plen == 2 and part[0] == UInt8(ord(".")) and part[1] == UInt8(ord("."))
        ):
            raise NameDefect.DotComponent
        if plen > MAX_COMPONENT_BYTES:
            raise NameDefect.ComponentTooLong
        if plen >= 2 and part[0] == UInt8(ord(".")) and part[1] == UInt8(ord("_")):
            raise NameDefect.AppleDouble
        start = end + 1
    if _reserved(path[0:first_end]):
        raise NameDefect.RootReserved
    return String(unsafe_from_utf8=path)


def check_target(target: Span[UInt8, _]) raises NameDefect -> String:
    """Checks the target of a symlink and returns it as text.

    A target is relative, at most 1024 bytes, with every byte in `0x21..=0x7e`
    (so no NUL) and no empty component or component over 255 bytes. `.` and
    `..` components are allowed here; where they lead is the walker's question.
    Raises the first rule the target breaks."""
    if not _is_utf8(target):
        raise NameDefect.ForbiddenByte
    var n = len(target)
    if n == 0:
        raise NameDefect.Empty
    if n > MAX_TARGET_BYTES:
        raise NameDefect.TooLong
    if target[0] == UInt8(ord("/")):
        raise NameDefect.Absolute
    if not _printable(target):
        raise NameDefect.ForbiddenByte
    var start = 0
    for end in range(n + 1):
        if end < n and target[end] != UInt8(ord("/")):
            continue
        var plen = end - start
        if plen == 0:
            raise NameDefect.EmptyComponent
        if plen > MAX_COMPONENT_BYTES:
            raise NameDefect.ComponentTooLong
        start = end + 1
    return String(unsafe_from_utf8=target)


def show(bytes: Span[UInt8, _]) -> String:
    """`bytes` as text for an error: lossy (each ill-formed part is a
    U+FFFD), and cut to 128 bytes."""
    var cut = len(bytes)
    if cut > MAX_SHOWN:
        cut = MAX_SHOWN
    return lossy(bytes[0:cut])


struct EntryDefect(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why an entry cannot join the tree built so far."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # An earlier entry has this path.
    comptime Duplicate = EntryDefect(_v=0)
    # An earlier entry has a path that differs only in ASCII case.
    comptime CaseCollision = EntryDefect(_v=1)
    # The parent directory is not an earlier entry of the stream.
    comptime ParentMissing = EntryDefect(_v=2)
    # The parent is an earlier entry, but not a directory.
    comptime ParentNotDirectory = EntryDefect(_v=3)
    # The paths and targets of the entries so far are more than the model may hold.
    comptime ModelTooLarge = EntryDefect(_v=4)

    def message(self) -> StaticString:
        """The message of the defect."""
        if self == Self.Duplicate:
            return "appears twice"
        elif self == Self.CaseCollision:
            return "differs only in case from an earlier entry"
        elif self == Self.ParentMissing:
            return "comes before its parent directory"
        elif self == Self.ParentNotDirectory:
            return "has a parent that is not a directory"
        return "is past the cap on the bytes of paths the tree model holds"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message())


struct LinkDefect(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a symlink is refused by the walker."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # Resolving the target, as the kernel does, steps above the tree root.
    comptime Escapes = LinkDefect(_v=0)
    # Resolving the target goes through something that is not a directory.
    comptime NotDirectory = LinkDefect(_v=1)
    # Resolving the target follows more than 8 symlinks.
    comptime TooManyHops = LinkDefect(_v=2)
    # The target reaches a missing entry and then `.` or `..`.
    comptime Dangling = LinkDefect(_v=3)
    # The walker's budget of steps for the whole tree ran out here.
    comptime OverBudget = LinkDefect(_v=4)

    def message(self) -> StaticString:
        """The message of the defect."""
        if self == Self.Escapes:
            return "resolves above the tree root"
        elif self == Self.NotDirectory:
            return "resolves through a file"
        elif self == Self.TooManyHops:
            return "follows more than 8 symlinks"
        elif self == Self.Dangling:
            return "dangles and then climbs"
        return "is where the walker ran out of steps"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message())


struct TreeRefusal(Copyable, Equatable, Movable, Writable):
    """Why a path, a symlink target or an entry of a layer is refused. The
    path is the text of `show`: escaped by the message, cut to 128 bytes."""

    # The path of an entry breaks a naming rule.
    comptime PATH: UInt8 = 0
    # The target of a symlink breaks a naming rule.
    comptime TARGET: UInt8 = 1
    # The entry cannot join the tree.
    comptime ENTRY: UInt8 = 2
    # The symlink fails the walker.
    comptime LINK: UInt8 = 3

    var kind: UInt8
    """Which refusal."""
    var path_text: String
    """The path of the entry or symlink."""
    var name_defect: NameDefect
    """`PATH`, `TARGET`: the rule broken."""
    var entry_defect: EntryDefect
    """`ENTRY`: why the entry cannot join."""
    var link_defect: LinkDefect
    """`LINK`: why the walker refuses it."""

    def __init__(
        out self,
        kind: UInt8,
        path_text: String,
        name_defect: NameDefect = NameDefect.Empty,
        entry_defect: EntryDefect = EntryDefect.Duplicate,
        link_defect: LinkDefect = LinkDefect.Escapes,
    ):
        self.kind = kind
        self.path_text = path_text
        self.name_defect = name_defect
        self.entry_defect = entry_defect
        self.link_defect = link_defect

    @staticmethod
    def path(path: String, defect: NameDefect) -> Self:
        """The path of an entry breaks a naming rule."""
        return Self(Self.PATH, path, name_defect=defect)

    @staticmethod
    def target(path: String, defect: NameDefect) -> Self:
        """The target of the symlink `path` breaks a naming rule."""
        return Self(Self.TARGET, path, name_defect=defect)

    @staticmethod
    def entry(path: String, defect: EntryDefect) -> Self:
        """The entry `path` cannot join the tree."""
        return Self(Self.ENTRY, path, entry_defect=defect)

    @staticmethod
    def link(path: String, defect: LinkDefect) -> Self:
        """The symlink `path` fails the walker."""
        return Self(Self.LINK, path, link_defect=defect)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path_text == other.path_text
            and self.name_defect == other.name_defect
            and self.entry_defect == other.entry_defect
            and self.link_defect == other.link_defect
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var shown = debug_quoted(self.path_text)
        if self.kind == Self.PATH:
            writer.write("path ", shown, " ", self.name_defect)
        elif self.kind == Self.TARGET:
            writer.write("target of the symlink ", shown, " ", self.name_defect)
        elif self.kind == Self.ENTRY:
            writer.write("entry ", shown, " ", self.entry_defect)
        else:
            writer.write("symlink ", shown, " ", self.link_defect)


struct Node(Copyable, Movable):
    """What an entry is."""

    # A directory.
    comptime DIR: UInt8 = 0
    # A regular file.
    comptime FILE: UInt8 = 1
    # A symlink, with its checked target.
    comptime LINK: UInt8 = 2

    var kind: UInt8
    """Which kind of entry."""
    var target: String
    """`LINK`: the checked target."""

    def __init__(out self, kind: UInt8, target: String = ""):
        self.kind = kind
        self.target = target

    @staticmethod
    def dir() -> Self:
        """A directory."""
        return Self(Self.DIR)

    @staticmethod
    def file() -> Self:
        """A regular file."""
        return Self(Self.FILE)

    @staticmethod
    def link(target: String) -> Self:
        """A symlink to `target`, which `check_target` has passed."""
        return Self(Self.LINK, target)


def _split_slash(text: String) -> List[String]:
    """`text` split at every `/` (an empty text is one empty part)."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for end in range(len(bytes) + 1):
        if end == len(bytes) or bytes[end] == UInt8(ord("/")):
            out.append(String(unsafe_from_utf8=bytes[start:end]))
            start = end + 1
    return out^


def _ascii_lower(text: String) -> String:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(_lower(b))
    return String(unsafe_from_utf8=Span(out))


def _search(keys: List[String], key: String) -> Int:
    """The index of the first of the sorted `keys` that is not below `key`."""
    var low = 0
    var high = len(keys)
    while low < high:
        var mid = (low + high) // 2
        if keys[mid] < key:
            low = mid + 1
        else:
            high = mid
    return low


struct Tree(Movable):
    """The entries admitted so far, by path."""

    var _paths: List[String]
    var _nodes: List[Node]
    var _folded: List[String]
    var _used: UInt64
    var _cap: UInt64

    def __init__(out self, cap: UInt64):
        """An empty tree whose model may hold `cap` bytes of paths (twice)
        and targets."""
        self._paths = List[String]()
        self._nodes = List[Node]()
        self._folded = List[String]()
        self._used = 0
        self._cap = cap

    def _find(self, path: String) -> Int:
        """The index of `path` among the entries, or -1."""
        var at = _search(self._paths, path)
        if at < len(self._paths) and self._paths[at] == path:
            return at
        return -1

    def add(mut self, path: String, node: Node) raises TreeRefusal:
        """Adds the entry at `path` (already checked by `check_path`). Raises
        the refusal when the path is taken, differs from a taken one only in
        case, has no earlier directory entry as its parent, or is past the
        cap of the model."""
        if self._find(path) >= 0:
            raise TreeRefusal.entry(path, EntryDefect.Duplicate)
        var folded = _ascii_lower(path)
        var slot = _search(self._folded, folded)
        if slot < len(self._folded) and self._folded[slot] == folded:
            raise TreeRefusal.entry(path, EntryDefect.CaseCollision)
        self._folded.insert(slot, folded)
        var target = UInt64(0)
        if node.kind == Node.LINK:
            target = UInt64(node.target.byte_length())
        var cost = MODEL_ENTRY_OVERHEAD + 2 * UInt64(path.byte_length()) + target
        if self._used > UInt64(0xFFFFFFFFFFFFFFFF) - cost:
            self._used = UInt64(0xFFFFFFFFFFFFFFFF)
        else:
            self._used += cost
        if self._used > self._cap:
            raise TreeRefusal.entry(path, EntryDefect.ModelTooLarge)
        var bytes = path.as_bytes()
        var last = -1
        for i in range(len(bytes)):
            if bytes[i] == UInt8(ord("/")):
                last = i
        if last >= 0:
            var parent = self._find(String(unsafe_from_utf8=bytes[0:last]))
            if parent < 0:
                raise TreeRefusal.entry(path, EntryDefect.ParentMissing)
            if self._nodes[parent].kind != Node.DIR:
                raise TreeRefusal.entry(path, EntryDefect.ParentNotDirectory)
        var at = _search(self._paths, path)
        self._paths.insert(at, path)
        self._nodes.insert(at, node.copy())

    def check_links(self) raises TreeRefusal:
        """Runs the walker over every symlink: each target is resolved the way
        the kernel does, against this model. Raises the refusal of the first
        symlink (in path order) that fails."""
        var links = UInt64(0)
        for i in range(len(self._nodes)):
            if self._nodes[i].kind == Node.LINK:
                links += 1
        var budget = WALK_BASE_STEPS + links * WALK_STEPS_PER_LINK
        for i in range(len(self._nodes)):
            if self._nodes[i].kind == Node.LINK:
                var defect = self._resolve(self._paths[i], self._nodes[i].target, budget)
                if defect:
                    raise TreeRefusal.link(self._paths[i], defect.value())

    def _resolve(self, at: String, target: String, mut budget: UInt64) -> Optional[LinkDefect]:
        """Resolves `target`, the target of the symlink at `at`, component by
        component. A symlink met on the way is followed (its target replaces
        it in the queue), `..` pops the directory resolved so far, and popping
        past the root is the escape. None when the target resolves."""
        var here = _split_slash(at)
        _ = here.pop()
        # the queue of components still to resolve, its front at the end of the list
        var todo = List[String]()
        var parts = _split_slash(target)
        for k in range(len(parts) - 1, -1, -1):
            todo.append(parts[k])
        var hops = 0
        while len(todo) > 0:
            var part = todo.pop()
            if budget == 0:
                return Optional[LinkDefect](LinkDefect.OverBudget)
            budget -= 1
            if part == ".":
                continue
            if part == "..":
                if len(here) == 0:
                    return Optional[LinkDefect](LinkDefect.Escapes)
                _ = here.pop()
                continue
            var path = String("")
            for k in range(len(here)):
                path += here[k]
                path += "/"
            path += part
            var found = self._find(path)
            if found < 0:
                for k in range(len(todo)):
                    if todo[k] == "." or todo[k] == "..":
                        return Optional[LinkDefect](LinkDefect.Dangling)
                return Optional[LinkDefect](None)
            var kind = self._nodes[found].kind
            if kind == Node.DIR:
                here.append(part)
            elif kind == Node.FILE:
                if len(todo) == 0:
                    return Optional[LinkDefect](None)
                return Optional[LinkDefect](LinkDefect.NotDirectory)
            else:
                hops += 1
                if hops > MAX_HOPS:
                    return Optional[LinkDefect](LinkDefect.TooManyHops)
                var next = _split_slash(self._nodes[found].target)
                for k in range(len(next) - 1, -1, -1):
                    todo.append(next[k])
        return Optional[LinkDefect](None)
