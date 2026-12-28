# =============================================================================
# names.mojo: the validated names of a bundle; here the diff id.
#
# The port of `DiffId` and `FieldParseError` of crates/js-bundle/src/names.rs.
#
# What differs from the Rust crate:
#   - `FieldParseError.what` is a `String` here, not a `&'static str`.
#   - `DiffId.from_sha256` is public (the packer and the extractor of this
#     package call it; it is crate-private in Rust).
#   - The serde conversions (`TryFrom<String>`, `Into<String>`) are `parse`
#     and `as_str`.
# =============================================================================

from crypto import hex_lower

from ._debug import debug_quoted

comptime _DIFF_ID_PREFIX = "sha256:"


struct FieldParseError(Copyable, Equatable, Movable, Writable):
    """A text that is not a valid tree name, diff id or dotted version. It
    writes `invalid <what>: <text, quoted>`."""

    # What was being parsed.
    var what: String
    # The text, as given.
    var text: String

    def __init__(out self, what: String, text: String):
        self.what = what
        self.text = text

    def __eq__(self, other: Self) -> Bool:
        return self.what == other.what and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("invalid ", self.what, ": ", debug_quoted(self.text))


struct TreeName(Copyable, Comparable, Equatable, Movable, Writable):
    """The name of a tree of a bundle, `[a-z][a-z0-9-]{0,31}`. It appears in
    `${tree:NAME}` placeholders."""

    # The longest tree name, in bytes.
    comptime MAX_LEN: Int = 32

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def parse(text: String) raises FieldParseError -> Self:
        """The tree name `text`, or the `FieldParseError` of a text that is
        not one."""
        var bytes = text.as_bytes()
        var ok = len(bytes) >= 1 and len(bytes) <= Self.MAX_LEN
        if ok:
            ok = bytes[0] >= UInt8(ord("a")) and bytes[0] <= UInt8(ord("z"))
        if ok:
            for i in range(1, len(bytes)):
                var b = bytes[i]
                if not (
                    (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
                    or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
                    or b == UInt8(ord("-"))
                ):
                    ok = False
                    break
        if not ok:
            raise FieldParseError("tree name", text)
        return Self(_checked=text)

    def as_str(self) -> String:
        """The name as text."""
        return self._v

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


struct DiffId(Copyable, Comparable, Equatable, Movable, Writable):
    """The digest of the uncompressed tar of a layer: `sha256:` and 64
    lowercase hex digits. It names the tree's directory in the store."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def parse(text: String) raises FieldParseError -> Self:
        """The diff id of `text`, or the `FieldParseError` of a text that is
        not `sha256:` and 64 lowercase hex digits."""
        var bytes = text.as_bytes()
        var prefix = _DIFF_ID_PREFIX.as_bytes()
        var ok = len(bytes) == len(prefix) + 64
        if ok:
            for i in range(len(prefix)):
                if bytes[i] != prefix[i]:
                    ok = False
                    break
        if ok:
            for i in range(len(prefix), len(bytes)):
                var b = bytes[i]
                if not ((b >= UInt8(ord("0")) and b <= UInt8(ord("9"))) or (b >= UInt8(ord("a")) and b <= UInt8(ord("f")))):
                    ok = False
                    break
        if not ok:
            raise FieldParseError("diff id", text)
        return Self(_checked=text)

    @staticmethod
    def from_sha256(digest: Array[UInt8, 32]) -> Self:
        """The diff id of a SHA-256 digest: `sha256:` and its 64 hex digits."""
        return Self(_checked=String(_DIFF_ID_PREFIX, hex_lower(Span(digest))))

    def as_str(self) -> String:
        """The id as text, with its `sha256:` prefix."""
        return self._v

    def hex(self) -> String:
        """The 64 hex digits, the name of the tree's directory."""
        return String(self._v[byte=7:])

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
