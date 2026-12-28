# =============================================================================
# template.mojo: placeholder strings (format section 1.3): text with
# `${tree:NAME}` and `${developer_dir}` and nothing else that expands.
#
# The port of crates/js-bundle/src/template.rs. The rules, which are the same
# for a bundle config's values, a job's environment values and a job's
# arguments:
#   - at most `MAX_VALUE_BYTES` bytes, and no control character: not NUL, a
#     line break, a tab, an escape or any other `Cc` character, nor U+2028,
#     U+2029, the bidirectional controls U+202A to U+202E and U+2066 to U+2069;
#   - the placeholders are `${tree:NAME}` (a valid tree name) and
#     `${developer_dir}`; any other `${` is refused;
#   - what follows a placeholder is empty or starts with `/`, and two
#     placeholders are never adjacent;
#   - in a path (the text after a placeholder, and a literal that starts with
#     `/`) no component is empty, `.` or `..`.
#
# What differs from the Rust crate: the map of trees `expand` takes is a list
# of `NamedPath`, and the serde conversions are `parse` and `as_str`.
# =============================================================================

from ._text import code_at, decode_width, is_forbidden_code
from .error import ExpandError, TemplateError
from .limits import MAX_VALUE_BYTES
from .names import TreeName
from .pairs import NamedPath


struct Segment(Copyable, Equatable, Movable):
    """One piece of a `Template`."""

    # Text that is used as written.
    comptime LIT: UInt8 = 0
    # `${tree:NAME}`: the directory of a tree of the bundle.
    comptime TREE: UInt8 = 1
    # `${developer_dir}`: the selected host Xcode's developer directory.
    comptime DEVELOPER_DIR: UInt8 = 2

    var kind: UInt8
    """Which piece."""
    var text: String
    """`LIT`: the text."""
    var name: TreeName
    """`TREE`: the tree."""

    def __init__(out self, kind: UInt8, text: String = "", name: TreeName = TreeName(_checked="a")):
        self.kind = kind
        self.text = text
        self.name = name.copy()

    @staticmethod
    def lit(text: String) -> Self:
        """Text that is used as written."""
        return Self(Self.LIT, text=text)

    @staticmethod
    def tree(name: TreeName) -> Self:
        """`${tree:NAME}`."""
        return Self(Self.TREE, name=name)

    @staticmethod
    def developer_dir() -> Self:
        """`${developer_dir}`."""
        return Self(Self.DEVELOPER_DIR)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def check_components(rest: Span[UInt8, _]) raises TemplateError:
    """Checks the components of a path, the part after its leading `/`: none
    is empty, `.` or `..`."""
    var start = 0
    var n = len(rest)
    for end in range(n + 1):
        if end < n and rest[end] != UInt8(ord("/")):
            continue
        var size = end - start
        if size == 0:
            raise TemplateError.empty_component()
        if rest[start] == UInt8(ord(".")):
            if size == 1:
                raise TemplateError.current_dir()
            if size == 2 and rest[start + 1] == UInt8(ord(".")):
                raise TemplateError.parent_dir()
        start = end + 1


def _find(bytes: Span[UInt8, _], from_: Int, first: UInt8, second: UInt8) -> Int:
    """The offset of the two bytes `first`, `second` in `bytes` from `from_`,
    or -1."""
    var at = from_
    while at + 1 < len(bytes):
        if bytes[at] == first and bytes[at + 1] == second:
            return at
        at += 1
    return -1


def _find_byte(bytes: Span[UInt8, _], from_: Int, needle: UInt8) -> Int:
    var at = from_
    while at < len(bytes):
        if bytes[at] == needle:
            return at
        at += 1
    return -1


def _split(text: String) raises TemplateError -> List[Segment]:
    var segments = List[Segment]()
    var bytes = text.as_bytes()
    var rest = 0
    while True:
        var start = _find(bytes, rest, UInt8(ord("$")), UInt8(ord("{")))
        if start < 0:
            break
        if start > rest:
            segments.append(Segment.lit(String(unsafe_from_utf8=bytes[rest:start])))
        var after = start + 2
        var end = _find_byte(bytes, after, UInt8(ord("}")))
        if end < 0:
            raise TemplateError.unterminated()
        var body = String(unsafe_from_utf8=bytes[after:end])
        if body == "developer_dir":
            segments.append(Segment.developer_dir())
        elif body.startswith("tree:"):
            var name = String(body[byte=5:])
            var bad = False
            var tree = TreeName(_checked="a")
            try:
                tree = TreeName.parse(name)
            except:
                bad = True
            if bad:
                raise TemplateError.bad_tree_name(name)
            segments.append(Segment.tree(tree))
        else:
            raise TemplateError.unknown(body)
        rest = end + 1
    if rest < len(bytes):
        segments.append(Segment.lit(String(unsafe_from_utf8=bytes[rest:])))
    return segments^


def _normalise(segments: List[Segment]) raises TemplateError:
    var after_placeholder = False
    for i in range(len(segments)):
        if segments[i].kind == Segment.LIT:
            var bytes = segments[i].text.as_bytes()
            if len(bytes) > 0 and bytes[0] == UInt8(ord("/")):
                check_components(bytes[1:])
            elif after_placeholder:
                raise TemplateError.attached()
            after_placeholder = False
        else:
            if after_placeholder:
                raise TemplateError.attached()
            after_placeholder = True


struct Template(Copyable, Equatable, Movable, Writable):
    """A string with placeholders, parsed and normalised."""

    var _text: String
    var _segments: List[Segment]

    def __init__(out self, *, _text: String, _segments: List[Segment]):
        self._text = _text
        self._segments = _segments.copy()

    @staticmethod
    def parse(text: String) raises TemplateError -> Self:
        """Parses and normalises a placeholder string, or raises the
        `TemplateError` of the first rule it breaks."""
        var bytes = text.as_bytes()
        if len(bytes) > MAX_VALUE_BYTES:
            raise TemplateError.too_long(MAX_VALUE_BYTES)
        for b in bytes:
            if b == 0:
                raise TemplateError.nul()
        for b in bytes:
            if b == UInt8(0x0A) or b == UInt8(0x0D):
                raise TemplateError.newline()
        var i = 0
        while i < len(bytes):
            var width = decode_width(bytes[i])
            if i + width > len(bytes):
                width = 1
            var code = code_at(bytes, i, width)
            if is_forbidden_code(code):
                raise TemplateError.control(code)
            i += width
        var segments = _split(text)
        _normalise(segments)
        return Self(_text=text, _segments=segments)

    def as_str(self) -> String:
        """The text as written."""
        return self._text

    def segments(self) -> List[Segment]:
        """The pieces, in order."""
        return self._segments.copy()

    def trees(self) -> List[TreeName]:
        """The trees the text names, in order, with repeats."""
        var out = List[TreeName]()
        for i in range(len(self._segments)):
            if self._segments[i].kind == Segment.TREE:
                out.append(self._segments[i].name.copy())
        return out^

    def uses_developer_dir(self) -> Bool:
        """Whether the text uses `${developer_dir}`."""
        for i in range(len(self._segments)):
            if self._segments[i].kind == Segment.DEVELOPER_DIR:
                return True
        return False

    def expand(self, trees: List[NamedPath], developer_dir: Optional[String]) raises ExpandError -> String:
        """Expands the placeholders. `trees` maps each tree of the bundle to
        its absolute directory and `developer_dir` is the selected Xcode's, if
        one is selected; the caller guarantees both are normalised absolute
        paths (as `materialise` does), so the result is normalised."""
        var out = String("")
        for i in range(len(self._segments)):
            ref segment = self._segments[i]
            if segment.kind == Segment.LIT:
                out += segment.text
            elif segment.kind == Segment.TREE:
                var found = False
                for k in range(len(trees)):
                    if trees[k].name == segment.name.as_str():
                        out += trees[k].path
                        found = True
                        break
                if not found:
                    raise ExpandError.unknown_tree(segment.name)
            else:
                if not developer_dir:
                    raise ExpandError.no_developer_dir()
                out += developer_dir.value()
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text and self._segments == other._segments

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)
