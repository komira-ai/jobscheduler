# =============================================================================
# path.mojo: the rules for the paths a job names: one implementation, so that
# the server, when it takes a job, and the agent, when it takes a start, check
# the same text with the same code.
#
# The port of `js_types::path` (crates/js-types/src/path.rs).
#
# Every rule reads the text alone: it splits on `/` and touches no file
# system. Whether a path exists, or where a link in it leads, is the agent's
# to find out when it opens the path.
#
#   relative   the run directory's paths: a working directory, an input's
#              `dest`, an output
#   absolute   a program, and a host path (of a layer or a mount)
#   target     where a mount appears in a job's file system
#   disjoint   relative paths that may neither repeat nor lie below one another
#   distinct   mount targets, which may lie below one another but not repeat
#
# A fault is a `PathFault`: which rule broke, never a byte of the path. The
# Rust `RUNTIME_PLACES` array is the private list `_runtime_places()` with its
# length `RUNTIME_PLACES_LEN`. Every length here counts bytes.
# =============================================================================

from .text import hidden

# The longest path any rule here accepts, in bytes: a relative path, an
# absolute one and a mount target, its leading `/` included.
comptime MAX_PATH_LEN: Int = 4096

# How many places of a job's file system the runtime keeps for itself.
comptime RUNTIME_PLACES_LEN: Int = 9


def _runtime_places() -> List[String]:
    """The places of a job's file system the runtime keeps for itself; a mount
    may name none of them, nor anything below one. Compared in lower case."""
    var out: List[String] = [
        "/proc",
        "/dev",
        "/sys",
        "/run/js-files",
        "/scratch",
        "/root",
        "/tmp",
        "/var/tmp",
        "/run",
    ]
    return out^


@fieldwise_init
struct PathFault(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Which rule a path broke. The text is fixed: it never holds a byte of
    the path."""

    var _v: UInt8

    # The path is empty, or has an empty or a `.` part (a `/` at its end, or
    # two in a row), or is a target of `/` alone.
    comptime Empty = PathFault(_v=0)
    # The path is longer than `MAX_PATH_LEN`.
    comptime TooLong = PathFault(_v=1)
    # The path holds a character its rule does not allow.
    comptime BadChars = PathFault(_v=2)
    # The path leaves where it is meant to be: a `..` part, a relative path
    # that starts with `/`, or an absolute one that does not.
    comptime Escapes = PathFault(_v=3)
    # Two paths of one list are equal, compared in lower case.
    comptime Duplicate = PathFault(_v=4)
    # One path of a list lies below another, compared in lower case.
    comptime Nested = PathFault(_v=5)
    # A mount target is one of the runtime places or lies below one.
    comptime RuntimePlace = PathFault(_v=6)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the fault's message."""
        if self == Self.Empty:
            writer.write("is empty or has an empty or `.` part")
        elif self == Self.TooLong:
            writer.write("is longer than the cap")
        elif self == Self.BadChars:
            writer.write("holds a character that is not allowed")
        elif self == Self.Escapes:
            writer.write("leaves its root")
        elif self == Self.Duplicate:
            writer.write("repeats another path")
        elif self == Self.Nested:
            writer.write("lies below another path")
        else:
            writer.write("names a place the runtime keeps for itself")


def _tail(text: String, start: Int) -> String:
    """The bytes of `text` from `start` on (`start` is at a character
    boundary: it follows an ASCII byte)."""
    var out = List[UInt8]()
    var b = text.as_bytes()
    for i in range(start, len(b)):
        out.append(b[i])
    return String(unsafe_from_utf8=Span(out))


def _lower(text: String) -> String:
    """`text` with the ASCII letters in lower case, every other byte kept."""
    var out = List[UInt8]()
    var b = text.as_bytes()
    for i in range(len(b)):
        var c = b[i]
        if c >= UInt8(ord("A")) and c <= UInt8(ord("Z")):
            out.append(c + UInt8(32))
        else:
            out.append(c)
    return String(unsafe_from_utf8=Span(out))


def _some_part(text: String, start: Int, dot_dot: Bool) -> Bool:
    """Whether some part of `text[start:]` split on `/` is `..` (when
    `dot_dot`) or is empty or `.` (otherwise). The empty text is one empty
    part."""
    var b = text.as_bytes()
    var n = len(b)
    var part = start
    var i = start
    while i <= n:
        if i == n or b[i] == UInt8(ord("/")):
            var size = i - part
            if dot_dot:
                if (
                    size == 2
                    and b[part] == UInt8(ord("."))
                    and b[part + 1] == UInt8(ord("."))
                ):
                    return True
            elif size == 0 or (size == 1 and b[part] == UInt8(ord("."))):
                return True
            part = i + 1
        i += 1
    return False


def relative(value: String, allow_empty: Bool) raises PathFault:
    """A relative path, or the empty path when `allow_empty`: at most
    `MAX_PATH_LEN` bytes, ASCII only, with no `:`, `,` or `\\` and no `hidden`
    character, not starting with `/`, and every part a name (not empty, not
    `.`, not `..`).

    ASCII keeps the comparisons of `disjoint` and `distinct` exact with a
    lower-case fold: a Mac agent runs on case-insensitive APFS, where `A` and
    `a`, or an accented letter composed and decomposed, are one name, and
    ASCII needs no Unicode tables. No `:` or `,`, so the path cannot add a
    field to a mount option string.

    Raises, in the order checked: `Empty` for the empty path, `TooLong`,
    `BadChars`, `Escapes` for a leading `/` or a `..` part, then `Empty` for
    an empty or `.` part."""
    if value.byte_length() == 0:
        if allow_empty:
            return
        raise PathFault.Empty
    if value.byte_length() > MAX_PATH_LEN:
        raise PathFault.TooLong
    for c in value.codepoints():
        var code = c.to_u32()
        if (
            hidden(c)
            or code >= 128
            or code == UInt32(ord(":"))
            or code == UInt32(ord(","))
            or code == UInt32(ord("\\"))
        ):
            raise PathFault.BadChars
    if value.as_bytes()[0] == UInt8(ord("/")) or _some_part(value, 0, True):
        raise PathFault.Escapes
    if _some_part(value, 0, False):
        raise PathFault.Empty


def absolute(value: String) raises PathFault:
    """An absolute path in normal form: not empty, at most `MAX_PATH_LEN`
    bytes, no `hidden` character (NUL and every control character among
    them), starting with `/`, with no `..` part and no empty or `.` part
    after it (so no `/` at its end, and not `/` alone). Any other character
    is allowed, `:` and `,` included: such a path is opened, never written
    into a mount option.

    Raises, in the order checked: `Empty` for the empty path, `TooLong`,
    `BadChars`, `Escapes` for no leading `/` or a `..` part, then `Empty` for
    an empty or `.` part."""
    if value.byte_length() == 0:
        raise PathFault.Empty
    if value.byte_length() > MAX_PATH_LEN:
        raise PathFault.TooLong
    for c in value.codepoints():
        if hidden(c):
            raise PathFault.BadChars
    if value.as_bytes()[0] != UInt8(ord("/")):
        raise PathFault.Escapes
    if _some_part(value, 1, True):
        raise PathFault.Escapes
    if _some_part(value, 1, False):
        raise PathFault.Empty


def target(value: String) raises PathFault:
    """Where a mount appears in a job's file system: at most `MAX_PATH_LEN`
    bytes, its leading `/` included; `/` and then a `relative` path (so
    ASCII, no `:`, `,` or `\\`, normal form, and not `/` alone); and none of
    the runtime places nor below one, compared in lower case.

    Raises, in the order checked: `Empty` for the empty target, `TooLong`,
    `Escapes` for no leading `/`; then the faults of `relative` for the rest,
    in its order (so a refused character is found before a `..` part, and `/`
    alone is `Empty`); then `RuntimePlace`."""
    if value.byte_length() == 0:
        raise PathFault.Empty
    if value.byte_length() > MAX_PATH_LEN:
        raise PathFault.TooLong
    if value.as_bytes()[0] != UInt8(ord("/")):
        raise PathFault.Escapes
    relative(_tail(value, 1), False)
    var folded = _lower(value)
    var fb = folded.as_bytes()
    var places = _runtime_places()
    for place in places:
        if folded.startswith(place):
            var size = place.byte_length()
            if size == len(fb) or fb[size] == UInt8(ord("/")):
                raise PathFault.RuntimePlace


def disjoint(paths: List[String]) raises PathFault:
    """No two of `paths` are equal, and none lies below another, once folded
    to lower case. An empty path is equal to another empty one and lies below
    none.

    Raises `Duplicate` for two equal paths, `Nested` for one below another;
    the first pair in list order decides."""
    _compare(paths, True)


def distinct(paths: List[String]) raises PathFault:
    """No two of `paths` are equal once folded to lower case; one may lie
    below another.

    Raises `Duplicate` for two equal paths."""
    _compare(paths, False)


def _below(inner: String, outer: String) -> Bool:
    """Whether `inner` is `outer` and then `/` and more."""
    if not inner.startswith(outer):
        return False
    var b = inner.as_bytes()
    return len(b) > outer.byte_length() and b[outer.byte_length()] == UInt8(ord("/"))


def _compare(paths: List[String], refuse_nesting: Bool) raises PathFault:
    """Every pair of `paths`, folded to lower case: equal is `Duplicate`, and
    one below the other is `Nested` when `refuse_nesting`."""
    var folded = List[String]()
    for p in paths:
        folded.append(_lower(p))
    for index in range(len(folded)):
        for other in range(index + 1, len(folded)):
            if folded[index] == folded[other]:
                raise PathFault.Duplicate
            if refuse_nesting and (
                _below(folded[index], folded[other])
                or _below(folded[other], folded[index])
            ):
                raise PathFault.Nested
