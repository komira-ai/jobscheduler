# =============================================================================
# path.mojo: the absolute path a profile may name, and why one is refused.
#
# The port of crates/js-mac-pool/src/seatbelt/path.rs.
#
# What differs from the Rust crate:
#   - `AbsPath::new(&Path)` is `AbsPath.from_bytes`: the Rust `Path` may be any bytes; here the bytes are checked
#     for UTF-8 (the `NotUtf8` refusal), then parsed.
#   - `PathError.Linked` carries its name as a `String`; every variant is a constructor of one struct.
#   - A control character is a Unicode `Cc` one: a byte below 32, 127, or a C1 one (U+0080 to U+009F, `C2 80` to
#     `C2 9F` in UTF-8).
# =============================================================================

from ._text import is_utf8

comptime MAX_PATH_BYTES = 1024
"""The longest path, in bytes."""

comptime _NOT_UTF8: UInt8 = 0
comptime _TOO_LONG: UInt8 = 1
comptime _NOT_ABSOLUTE: UInt8 = 2
comptime _CONTROL: UInt8 = 3
comptime _ROOT: UInt8 = 4
comptime _NOT_NORMAL: UInt8 = 5
comptime _LINKED: UInt8 = 6


struct PathError(Copyable, Equatable, Movable, Writable):
    """Why a path is refused. It writes the message of the Rust crate's `PathError`."""

    var _kind: UInt8
    var _name: String

    def __init__(out self, *, _kind: UInt8, _name: String = String()):
        self._kind = _kind
        self._name = _name

    @staticmethod
    def not_utf8() -> Self:
        """The bytes are not UTF-8."""
        return Self(_kind=_NOT_UTF8)

    @staticmethod
    def too_long() -> Self:
        """The path is longer than `MAX_PATH_BYTES`."""
        return Self(_kind=_TOO_LONG)

    @staticmethod
    def not_absolute() -> Self:
        """The path does not start with `/`."""
        return Self(_kind=_NOT_ABSOLUTE)

    @staticmethod
    def control() -> Self:
        """The path holds a control character."""
        return Self(_kind=_CONTROL)

    @staticmethod
    def root() -> Self:
        """The path is `/`."""
        return Self(_kind=_ROOT)

    @staticmethod
    def not_normal() -> Self:
        """The path has an empty, `.` or `..` component."""
        return Self(_kind=_NOT_NORMAL)

    @staticmethod
    def linked(name: String) -> Self:
        """The path starts with `/<name>`, one of the links `var`, `tmp`, `etc`."""
        return Self(_kind=_LINKED, _name=name)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _NOT_UTF8:
            writer.write("path is not valid UTF-8")
        elif self._kind == _TOO_LONG:
            writer.write("path is too long")
        elif self._kind == _NOT_ABSOLUTE:
            writer.write("path is not absolute")
        elif self._kind == _CONTROL:
            writer.write("path contains a control character")
        elif self._kind == _ROOT:
            writer.write("path is the root directory")
        elif self._kind == _NOT_NORMAL:
            writer.write("path is not in normal form")
        else:
            writer.write("path starts with /", self._name, ", a symbolic link; use the canonical /private spelling")


def _has_control(bytes: Span[UInt8, _]) -> Bool:
    var n = len(bytes)
    for i in range(n):
        var b = bytes[i]
        if b < 32 or b == 127:
            return True
        if b == 0xC2 and i + 1 < n and bytes[i + 1] >= 0x80 and bytes[i + 1] <= 0x9F:
            return True
    return False


struct AbsPath(Copyable, Comparable, Equatable, Movable, Writable):
    """An absolute path in normal form: UTF-8, at most `MAX_PATH_BYTES`, no control character, no empty, `.` or `..`
    component, not `/`, and not below `/var`, `/tmp` or `/etc` (the links of macOS; the `/private` spelling is the
    real one). It is the only path type a profile takes, and the parameter values of a profile are these."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def parse(text: String) raises PathError -> Self:
        """The path `text`, or the first rule it breaks: too long, not absolute, control, root, not normal, linked."""
        if text.byte_length() > MAX_PATH_BYTES:
            raise PathError.too_long()
        var bytes = text.as_bytes()
        if len(bytes) == 0 or bytes[0] != 47:
            raise PathError.not_absolute()
        if _has_control(bytes):
            raise PathError.control()
        if len(bytes) == 1:
            raise PathError.root()
        var start = 1
        var first = String()
        var first_seen = False
        for i in range(1, len(bytes) + 1):
            if i == len(bytes) or bytes[i] == 47:
                var width = i - start
                if width == 0:
                    raise PathError.not_normal()
                if width == 1 and bytes[start] == 46:
                    raise PathError.not_normal()
                if width == 2 and bytes[start] == 46 and bytes[start + 1] == 46:
                    raise PathError.not_normal()
                if not first_seen:
                    first = String(unsafe_from_utf8=bytes[start:i])
                    first_seen = True
                start = i + 1
        if first == "var" or first == "tmp" or first == "etc":
            raise PathError.linked(first)
        return Self(_checked=text)

    @staticmethod
    def from_bytes(bytes: Span[UInt8, _]) raises PathError -> Self:
        """The path of `bytes`, which are refused with `NotUtf8` when they are not UTF-8 (the Rust `AbsPath::new`)."""
        if not is_utf8(bytes):
            raise PathError.not_utf8()
        return Self.parse(String(unsafe_from_utf8=bytes))

    def as_str(self) -> String:
        """The path as text."""
        return self._v

    def child(self, name: String) raises PathError -> Self:
        """The path of `name` inside this one: one more normal component."""
        if "/" in name:
            raise PathError.not_normal()
        return Self.parse(self._v + "/" + name)

    def starts_with(self, other: Self) -> Bool:
        """Whether this path is `other` or lies below it, by whole components."""
        if not self._v.startswith(other._v):
            return False
        var rest = self._v.byte_length() - other._v.byte_length()
        return rest == 0 or self._v.as_bytes()[other._v.byte_length()] == 47

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._v)


def sorted_unique_paths(var paths: List[AbsPath]) -> List[AbsPath]:
    """`paths` sorted by their bytes with repeats dropped (a `BTreeSet<AbsPath>` collected)."""
    var out = List[AbsPath]()
    for i in range(len(paths)):
        var at = len(out)
        var dup = False
        for k in range(len(out)):
            if paths[i] == out[k]:
                dup = True
                break
            if paths[i] < out[k]:
                at = k
                break
        if dup:
            continue
        out.insert(at, paths[i].copy())
    return out^
