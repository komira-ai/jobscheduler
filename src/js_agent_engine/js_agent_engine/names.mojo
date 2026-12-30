# =============================================================================
# names.mojo: the name of a container and the id the engine prints for it.
#
# The port of `container_name`, `agent_tag`, `is_id` and `check` and the
# constants `NAME_PREFIX`, `TAG_LEN`, `NAME_MAX` and `ID_LEN` of
# crates/js-agent/src/cli_runtime/mod.rs.
# =============================================================================

from js_agent_core.runtime import RunHandle

from .engine import CliError

comptime NAME_PREFIX: StaticString = "js-"
"""What a container's name starts with; the agent tag and the run id follow."""
comptime NAME_MAX: Int = 128
"""The longest container name made."""
comptime TAG_LEN: Int = 16
"""The digits of the agent tag in a container's name."""
comptime ID_LEN: Int = 64
"""The digits of a container id, as `ps --no-trunc` prints it."""

comptime _HEX: StaticString = "0123456789abcdef"


def agent_tag(host_id: String) -> String:
    """A host id as `TAG_LEN` hexadecimal digits (FNV-1a over its bytes): a
    short stable stand-in that is in the grammar of container names whatever
    the id holds."""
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


def container_name(host_id: String, run_id: String) raises CliError -> String:
    """`js-<agent tag>-<run id>`, when that is a name the engines take: a run
    id of `[A-Za-z0-9._-]`, not empty, and a name of at most `NAME_MAX`
    bytes."""
    var fits = run_id.byte_length() > 0 and NAME_PREFIX.byte_length() + TAG_LEN + 1 + run_id.byte_length() <= NAME_MAX
    for byte in run_id.as_bytes():
        if not _is_word(byte):
            fits = False
    if not fits:
        raise CliError.name()
    return String(NAME_PREFIX) + agent_tag(host_id) + "-" + run_id


def is_id(text: String) -> Bool:
    """Whether `text` is a container id as `ps --no-trunc` prints it: 64
    lower-case hexadecimal digits."""
    if text.byte_length() != ID_LEN:
        return False
    for byte in text.as_bytes():
        if not ((byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)):
            return False
    return True


def check_id(id: RunHandle) raises CliError:
    """Requires that `id` is safe to put in an argument or a filter."""
    if not is_id(id.id):
        raise CliError.bad_id()
