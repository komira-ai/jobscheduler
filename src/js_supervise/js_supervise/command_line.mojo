# =============================================================================
# command_line.mojo: the words of a supervisor's command line, and the lease
# the fourth of them names.
#
# The port of `names_lease` and `arguments` of `crates/js-supervise/src/lib.rs`.
# A command line is a `List` of words, each a `List[UInt8]` (a word is bytes,
# not necessarily text); the Rust iterators over borrowed slices are lists
# here. `split_nul` is the Rust `cmdline.split(|byte| *byte == 0)` of
# `linux.rs`.
# =============================================================================

from ._fdio import bytes_of


def split_nul(bytes: Span[UInt8, _]) -> List[List[UInt8]]:
    """The pieces of `bytes` between its NUL bytes: one more than there are
    NULs, so an empty piece follows a final NUL, and `bytes` with no NUL is
    one piece (an empty `bytes` is one empty piece)."""
    var pieces = List[List[UInt8]]()
    var piece = List[UInt8]()
    for i in range(len(bytes)):
        if bytes[i] == 0:
            pieces.append(piece^)
            piece = List[UInt8]()
        else:
            piece.append(bytes[i])
    pieces.append(piece^)
    return pieces^


def names_lease(words: List[List[UInt8]], lease: String) -> Bool:
    """Whether the command line `words` names `lease` as the lease: its fourth
    word, where every arm puts it (`<daemon> <mode> <crun> <lease> ...` on
    Linux)."""
    if len(words) < 4:
        return False
    return words[3] == bytes_of(lease)


def arguments(area: Span[UInt8, _]) -> Optional[List[List[UInt8]]]:
    """The words of a command line in the area `sysctl(KERN_PROCARGS2)` gives
    on macOS: the argument count (a native-endian `i32`), the executable's
    path, NUL bytes up to the first argument, then that many NUL-terminated
    arguments (the environment, after them, is not read). Nothing when the
    area is too short to hold the count and the path, or the count is
    negative; an area cut short yields the words it holds. A first argument
    that is empty cannot be told from the NUL bytes before it, so it is not a
    word of the result."""
    if len(area) < 4:
        return None
    # The count is native-endian. Every host this runs on (x86-64 Linux, Apple
    # silicon) is little-endian, so it is read as that.
    var raw = UInt32(area[0]) | (UInt32(area[1]) << 8) | (UInt32(area[2]) << 16) | (UInt32(area[3]) << 24)
    if raw >= UInt32(0x80000000):
        return None  # a negative count
    var count = Int(raw)
    var path_end = -1
    for i in range(4, len(area)):
        if area[i] == 0:
            path_end = i
            break
    if path_end < 0:
        return None
    var first = len(area)
    for i in range(path_end, len(area)):
        if area[i] != 0:
            first = i
            break
    var words = split_nul(area[first:])
    var out = List[List[UInt8]]()
    for i in range(min(len(words), count)):
        out.append(words[i].copy())
    return Optional[List[List[UInt8]]](out^)
