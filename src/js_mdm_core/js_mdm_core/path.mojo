# =============================================================================
# path.mojo: absolute paths on the host the units name.
#
# The port of crates/js-mdm-core/src/path.rs. An `AbsPath` starts with `/`, names at least one component and has no
# empty, `.` or `..` component and no NUL byte, so joining a relative name to it stays inside it.
# =============================================================================

from ._text import debug_quote, find_byte, slice_of

comptime _NOT_ABSOLUTE: UInt8 = 0
comptime _EMPTY: UInt8 = 1
comptime _COMPONENT: UInt8 = 2


struct PathError(Copyable, Equatable, Movable, Writable):
    """Why a string is not an `AbsPath`. It writes the message of the Rust crate's `PathError`."""

    var _kind: UInt8
    var _text: String

    def __init__(out self, *, _kind: UInt8, _text: String):
        self._kind = _kind
        self._text = _text

    @staticmethod
    def not_absolute(text: String) -> Self:
        """`text` does not start with `/`."""
        return Self(_kind=_NOT_ABSOLUTE, _text=text)

    @staticmethod
    def empty(text: String) -> Self:
        """`text` is `/` alone."""
        return Self(_kind=_EMPTY, _text=text)

    @staticmethod
    def component(text: String) -> Self:
        """`text` has an empty, `.` or `..` component, or a NUL byte."""
        return Self(_kind=_COMPONENT, _text=text)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._text == other._text


    def write_to(self, mut writer: Some[Writer]):
        var quoted = debug_quote(self._text)
        if self._kind == _NOT_ABSOLUTE:
            writer.write(quoted, " is not absolute")
        elif self._kind == _EMPTY:
            writer.write(quoted, " names no file or directory")
        else:
            writer.write(quoted, " has an empty, `.` or `..` component, or a NUL byte")


struct AbsPath(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """An absolute path such as `/var/lib/js-mdm`."""

    var _path: String

    def __init__(out self, *, _path: String):
        self._path = _path

    @staticmethod
    def parse(text: String) raises PathError -> Self:
        """`text` as an `AbsPath`, or why it is not one."""
        if not text.startswith("/"):
            raise PathError.not_absolute(text)
        if text.byte_length() == 1:
            raise PathError.empty(text)
        var bytes = text.as_bytes()
        var start = 1
        for i in range(1, len(bytes) + 1):
            if i == len(bytes) or bytes[i] == 47:
                var part = slice_of(text, start, i)
                if part.byte_length() == 0 or part == "." or part == ".." or find_byte(part, 0) >= 0:
                    raise PathError.component(text)
                start = i + 1
        return Self(_path=text)

    def as_str(self) -> String:
        """The path as text."""
        return self._path

    def __eq__(self, other: Self) -> Bool:
        return self._path == other._path


    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._path)
