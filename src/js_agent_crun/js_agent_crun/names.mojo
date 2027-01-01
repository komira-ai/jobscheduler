# =============================================================================
# names.mojo: the name of a lease and the tag of an agent in it.
#
# The port of `NAME_PREFIX`, `TAG_LEN`, `NAME_MAX`, `container_name` and
# `agent_tag` of crates/js-agent/src/cli_runtime/mod.rs. The Mojo docker
# runtime has the same functions in js_agent_engine.names; this package does
# not depend on that one (its closure holds the engine), so the port is made
# again here, and test_names.mojo pins the same values.
#
# Differences from Rust: the refusal is a `NameError` of the kind `BAD_RUN_ID`
# (Rust's `CliError::Name`), with the text of that error.
# =============================================================================

comptime NAME_PREFIX: StaticString = "js-"
"""What a lease's name starts with; the agent tag and the run id follow."""
comptime TAG_LEN: Int = 16
"""The digits of the agent tag in a lease's name."""
comptime NAME_MAX: Int = 128
"""The longest lease name made."""

comptime _HEX: StaticString = "0123456789abcdef"


struct NameErrorKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Why a name was refused."""

    var _v: Int

    comptime BAD_RUN_ID = NameErrorKind(0)
    """The run id is empty, too long for a name, or holds a byte outside
    `[A-Za-z0-9._-]`."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct NameError(Copyable, Equatable, Movable, Writable):
    """A run id that cannot be made a lease name."""

    var kind: NameErrorKind
    """What was wrong."""
    var message: String
    """The text of the refusal."""

    def __init__(out self, kind: NameErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def agent_tag(host_id: String) -> String:
    """A host id as `TAG_LEN` lowercase hexadecimal digits (FNV-1a 64 over its
    bytes): a short stable stand-in that is in the grammar of lease names
    whatever the id holds."""
    var hash = UInt64(0xCBF29CE484222325)
    for byte in host_id.as_bytes():
        hash = (hash ^ UInt64(byte)) * UInt64(0x100000001B3)
    var out = String()
    var digits = _HEX.as_bytes()
    for i in range(TAG_LEN):
        out += chr(Int(digits[Int((hash >> UInt64(60 - 4 * i)) & 15)]))
    return out^


def _is_word(byte: UInt8) -> Bool:
    return (
        (byte >= 48 and byte <= 57)
        or (byte >= 65 and byte <= 90)
        or (byte >= 97 and byte <= 122)
        or byte == 46
        or byte == 95
        or byte == 45
    )


def container_name(host_id: String, run_id: String) raises NameError -> String:
    """`js-<agent tag>-<run id>`, when that is a name the runtimes take: a run
    id of `[A-Za-z0-9._-]`, not empty, and a name of at most `NAME_MAX` bytes.

    Raises:
        `NameError` of the kind `BAD_RUN_ID` for any other run id.
    """
    var fits = run_id.byte_length() > 0 and NAME_PREFIX.byte_length() + TAG_LEN + 1 + run_id.byte_length() <= NAME_MAX
    for byte in run_id.as_bytes():
        if not _is_word(byte):
            fits = False
    if not fits:
        raise NameError(NameErrorKind.BAD_RUN_ID, "the run id cannot be made a container name")
    return String(NAME_PREFIX) + agent_tag(host_id) + "-" + run_id
