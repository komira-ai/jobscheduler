# =============================================================================
# size_class.mojo: the class a job is sized by when it leaves its CPU or memory
# to the scheduler, in its label form.
#
# The port of `js_types::size_class` (crates/js-types/src/size_class.rs). The
# class is the value of the job's label `SIZE_CLASS_LABEL`
# (`docs/design/sizing.md`, section 7.7), which names the class of a job that
# sends no history key in its own field (`HistoryKey`, which takes a target's
# full path as it is). A client names the work a job runs there, so that every
# run of that work reads and teaches one history.
#
# A target's name (`root//crates/js-sched:js-sched`) is not a label value,
# which is 1 to 63 bytes of `[a-z0-9._-]`, so `SizeClass.of_target` writes it
# as one:
#
#   - letters are lowered, and every run of bytes outside `[a-z0-9_-]` (`//`,
#     `/`, `:`, `.`, a space, anything not ASCII) is one `.`; the result starts
#     and ends with a letter or a digit. `root//crates/js-sched:js-sched` is
#     `root.crates.js-sched.js-sched`, and `cell//:name` is `cell.name`.
#   - a result longer than 63 bytes keeps its last 46 bytes (the package's end
#     and the target's own name), from the first whole word in them (a word cut
#     in two is dropped, unless the 46 bytes are one word), and adds `-` and the
#     16 hex digits of the 64-bit FNV-1a hash of the whole result, so two long
#     targets that end alike are still two classes.
#
# Two targets whose names differ only in the case of a letter or in which
# separators stand between the same words are one class, and share a history. A
# name with no letter or digit has no class.
#
# The Rust code works on `char`s; this port works on bytes, which gives the
# same result because every byte of a non-ASCII character is outside
# `[a-z0-9_-]` and the run of them becomes one `.`.
# =============================================================================

from .labels import MAX_VALUE_LEN

# The label whose value names a job's class (`size-class`): the name of the
# work, such as the build target it runs. A client that runs different work
# under one image and command names it, so that each work has its own history;
# without it, every run of an image and command shares one.
comptime SIZE_CLASS_LABEL = "size-class"

# The label whose value names a job's fallback class (`size-fallback`): a
# class, written as a `SIZE_CLASS_LABEL` value is, whose history sizes the job
# while its own class has too few runs, such as the kind of build step
# (`zig-cc`, `cargo-test`) a target's action is. The fallback class is the class
# of that name: a job whose `size-class` is `zig-cc` and one whose
# `size-fallback` is `zig-cc` read and teach one history (`docs/design/sizing.md`,
# 7.8).
comptime SIZE_FALLBACK_LABEL = "size-fallback"

# The bytes a long name keeps: a label value's 63, less `-` and 16 hex digits.
comptime _KEPT_LEN: Int = MAX_VALUE_LEN - 17

# The 64-bit FNV-1a offset basis.
comptime _FNV_OFFSET: UInt64 = 0xCBF29CE484222325

# The 64-bit FNV-1a prime.
comptime _FNV_PRIME: UInt64 = 0x00000100000001B3

# ASCII bytes the class is made of.
comptime _DOT: UInt8 = 0x2E


struct SizeClass(Copyable, Comparable, Equatable, Movable):
    """A job's size class, a valid value of the label `SIZE_CLASS_LABEL` that
    starts and ends with a letter or a digit."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def of_target(target: String) -> Optional[Self]:
        """The class of the build target named `target` (see the module
        header); None when the name holds no ASCII letter or digit."""
        var tb = target.as_bytes()
        var readable = List[UInt8]()
        for i in range(len(tb)):
            var c = tb[i]
            if c >= 0x41 and c <= 0x5A:
                c += 0x20
            if _is_word_byte(c) or c == 0x5F or c == 0x2D:
                readable.append(c)
            elif not (len(readable) > 0 and readable[len(readable) - 1] == _DOT):
                readable.append(_DOT)
        # Trim every byte that is not a letter or a digit from both ends.
        var start = 0
        var end = len(readable)
        while start < end and not _is_word_byte(readable[start]):
            start += 1
        while end > start and not _is_word_byte(readable[end - 1]):
            end -= 1
        if start == end:
            return Optional[Self]()
        var trimmed = List[UInt8]()
        for i in range(start, end):
            trimmed.append(readable[i])
        if len(trimmed) <= MAX_VALUE_LEN:
            return Optional[Self](Self(_checked=_text(trimmed, 0, len(trimmed))))
        # Keep the last `_KEPT_LEN` bytes; a word cut in two is dropped.
        var from_at = len(trimmed) - _KEPT_LEN
        var kept_from = from_at
        if trimmed[from_at - 1] != _DOT:
            for i in range(from_at, len(trimmed)):
                if trimmed[i] == _DOT:
                    kept_from = i + 1
                    break
        while not _is_word_byte(trimmed[kept_from]):
            kept_from += 1
        var kept = _text(trimmed, kept_from, len(trimmed))
        return Optional[Self](Self(_checked=kept + "-" + _hex16(_fnv1a(trimmed))))

    def as_str(self) -> String:
        """The class as the label's value."""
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


def _is_word_byte(c: UInt8) -> Bool:
    """Whether `c` is a lowercase ASCII letter or an ASCII digit."""
    return (c >= 0x61 and c <= 0x7A) or (c >= 0x30 and c <= 0x39)


def _text(bytes: List[UInt8], start: Int, end: Int) -> String:
    """The ASCII bytes from `start` up to `end` as text."""
    var out = String("")
    for i in range(start, end):
        out += chr(Int(bytes[i]))
    return out^


def _fnv1a(bytes: List[UInt8]) -> UInt64:
    """The 64-bit FNV-1a hash of `bytes`."""
    var h = _FNV_OFFSET
    for i in range(len(bytes)):
        h = (h ^ UInt64(bytes[i])) * _FNV_PRIME
    return h


def _hex16(value: UInt64) -> String:
    """`value` as 16 lowercase hex digits."""
    var alphabet = String("0123456789abcdef")
    var digits = alphabet.as_bytes()
    var out = String("")
    for i in range(16):
        var shift = UInt64(60 - 4 * i)
        out += chr(Int(digits[Int((value >> shift) & 0xF)]))
    return out^
