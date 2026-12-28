# =============================================================================
# key.mojo: the name a learned profile is kept under.
#
# The port of crates/js-usage/src/key.rs (`MAX_KEY_LEN`, `BadKey`,
# `ProfileKey`).
#
# Differences from the Rust code: `BadKey` is a tagged struct (`BadKey.Length`,
# `BadKey.First`, `BadKey.Byte`); `ProfileKey.parse` raises it.
# =============================================================================

# The longest a `ProfileKey` may be, in bytes.
comptime MAX_KEY_LEN: Int = 128


@fieldwise_init
struct BadKey(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a string is not a `ProfileKey`."""

    var _v: UInt8

    # The string is empty or longer than `MAX_KEY_LEN` bytes.
    comptime Length = BadKey(_v=0)
    # The first byte is not `0-9` or `a-z`.
    comptime First = BadKey(_v=1)
    # The string holds a byte outside `0-9`, `a-z`, `.`, `_` and `-`.
    comptime Byte = BadKey(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the variant."""
        if self._v == 0:
            writer.write("a profile key is 1 to ", MAX_KEY_LEN, " bytes")
        elif self._v == 1:
            writer.write("a profile key starts with 0-9 or a-z")
        else:
            writer.write(
                "a profile key holds only 0-9, a-z, '.', '_' and '-'"
            )


def _digit_or_lower(b: UInt8) -> Bool:
    """Whether `b` is `0-9` or `a-z`."""
    return (b >= 0x30 and b <= 0x39) or (b >= 0x61 and b <= 0x7A)


struct ProfileKey(Copyable, Movable, Equatable, Comparable, Writable):
    """The name of an action key's profile: 1 to 128 bytes of `0-9`, `a-z`,
    `.`, `_`, `-`, the first of them `0-9` or `a-z`.

    The grammar is strict so that a key is one URL segment and one state-store
    key component, and so that nothing a client sends can reach a store key or
    a log line unchecked. The caller supplies the name; this package stores and
    serves the string only. Keys order bytewise by their text."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked.copy()

    @staticmethod
    def parse(text: String) raises BadKey -> Self:
        """The key named `text`. Raises `BadKey` when `text` is not 1 to 128
        bytes of the allowed set."""
        var bytes = text.as_bytes()
        if len(bytes) == 0 or len(bytes) > MAX_KEY_LEN:
            raise BadKey.Length
        if not _digit_or_lower(bytes[0]):
            raise BadKey.First
        for i in range(len(bytes)):
            var b = bytes[i]
            if not (
                _digit_or_lower(b) or b == 0x2E or b == 0x5F or b == 0x2D
            ):
                raise BadKey.Byte
        return Self(_checked=text)

    def as_str(self) -> String:
        """The name."""
        return self._v.copy()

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
        """Writes the name."""
        writer.write(self._v)
