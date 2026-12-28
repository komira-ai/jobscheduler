# =============================================================================
# tree.mojo: the path rules of a layer.
#
# The port of the naming rules of crates/js-bundle/src/tree.rs: the length and
# depth constants, `NameDefect`, `check_path` and `check_target`. The in-memory
# tree model, the symlink walker, `EntryDefect`, `LinkDefect`, `TreeRefusal`
# and `show` stay for step J33.
#
# What differs from the Rust crate:
#   - `NameDefect` is a struct of constants with a message, not an enum with
#     `thiserror`; `String(defect)` is the Rust `to_string()`.
#   - The checks take a `Span[UInt8]` and return the checked text as a
#     `String`, or raise `NameDefect`. Rust's `from_utf8` check is kept: bytes
#     that are not UTF-8 are `ForbiddenByte` before any other rule is tried.
# =============================================================================

# The longest whole relative path, in bytes (64 components of 255 bytes would
# overrun `PATH_MAX` and break every path-based consumer).
comptime MAX_PATH_BYTES: Int = 512
# The longest component of a path, in bytes.
comptime MAX_COMPONENT_BYTES: Int = 255
# The most components in a path.
comptime MAX_DEPTH: Int = 64
# The longest symlink target, in bytes.
comptime MAX_TARGET_BYTES: Int = 1024
# The default cap on the bytes the model of a tree may hold: 256 MiB.
comptime DEFAULT_MODEL_BYTES: UInt64 = 1 << 28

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
