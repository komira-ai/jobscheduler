# =============================================================================
# history_key.mojo: the key a job's usage history is kept under.
#
# The port of `js_types::history_key` (crates/js-types/src/history_key.rs). The
# key is what a client sends in the job's own field (`JobSpec.history_key`,
# `docs/design/sizing.md`, section 7.7): the work the job runs, one key per
# kind of work. For a build action it is the full path of its build target and
# the kind of the action, as the build tool names them
# (`komira//src/json:json mojo_compile`). The key names the job's class: the
# scheduler keys the class's history by it, logs it and keeps it in the job's
# usage record as it is, never lowered, cut or hashed into another name.
#
# A key is 1 to `MAX_HISTORY_KEY_LEN` bytes of printable ASCII (0x20 to 0x7e):
# a space, a slash or a colon is kept, and a line break, a tab or any other
# control byte, or any byte that is not ASCII, is refused, so the key always
# fits on one line of a log.
# =============================================================================

# The longest a `HistoryKey` may be, in bytes.
comptime MAX_HISTORY_KEY_LEN: Int = 512


@fieldwise_init
struct HistoryKeyError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a text is not a `HistoryKey`: `Length` (empty or longer than
    `MAX_HISTORY_KEY_LEN` bytes) or `Byte` (a byte outside printable ASCII).
    It writes the Rust message."""

    var _v: UInt8

    # The text is empty or longer than `MAX_HISTORY_KEY_LEN` bytes.
    comptime Length = HistoryKeyError(0)
    # The text holds a byte outside printable ASCII.
    comptime Byte = HistoryKeyError(1)

    def code(self) -> StaticString:
        """The word a refusal names the fault by: `bad-length` or
        `not-printable-ascii`."""
        if self._v == 0:
            return "bad-length"
        return "not-printable-ascii"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the fault."""
        if self._v == 0:
            writer.write("a history key is 1 to ", MAX_HISTORY_KEY_LEN, " bytes")
        else:
            writer.write("a history key holds only printable ASCII (0x20 to 0x7e)")


struct HistoryKey(Copyable, Comparable, Equatable, Movable):
    """A job's history key as its client sent it: 1 to `MAX_HISTORY_KEY_LEN`
    bytes of printable ASCII, kept byte for byte (see the module header)."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def parse(text: String) raises HistoryKeyError -> Self:
        """The key `text`. Raises `HistoryKeyError.Length` for an empty text or
        one over `MAX_HISTORY_KEY_LEN` bytes, else `HistoryKeyError.Byte` for
        one holding a byte outside 0x20 to 0x7e."""
        var n = text.byte_length()
        if n == 0 or n > MAX_HISTORY_KEY_LEN:
            raise HistoryKeyError.Length
        var bytes = text.as_bytes()
        for i in range(n):
            if bytes[i] < 0x20 or bytes[i] > 0x7E:
                raise HistoryKeyError.Byte
        return Self(_checked=text)

    def as_str(self) -> String:
        """The key, as the client sent it."""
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
