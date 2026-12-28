# =============================================================================
# network.mojo: what network a job asks for: a level, `JobNetwork`, and the
# ports it declares, `PortMap`. The agent's flags are the ceiling a job cannot
# exceed; a job that asks for more is refused, never run with less.
#
# The port of `js_types::network` (crates/js-types/src/network.rs).
#
# The serde spelling of a level (kebab case) is its text form: `name`, `write_to`
# and `JobNetwork.parse`. A `PortMap` has no text form here.
# =============================================================================

from ._debug import debug_quoted


@fieldwise_init
struct UnknownJobNetwork(Copyable, Movable, Equatable, Writable):
    """A text that names no network level; `value` is the text."""

    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        writer.write(
            "unknown network level ",
            debug_quoted(self.value),
            "; known: none, allow-list, open",
        )


@fieldwise_init
struct JobNetwork(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """How much network a job's container has. The levels are ordered,
    `None < AllowList < Open`, so a level is within a ceiling when it is not
    above it. Text and the wire spell them `none`, `allow-list` and `open`; a
    text this version does not know is refused, so a job is never run at a
    level it did not name.

    It is not the `NetworkLevel` of a native job on the agent wire (`off`,
    `loopback`, `on`, `open`), which is a macOS sandbox setting; a Mac agent
    reads its `off`, `on` and `open` as `none`, `allow-list` and `open`."""

    var _v: UInt8

    # No route out: loopback only, in the job's own network namespace. The
    # default.
    comptime None_ = JobNetwork(_v=0)
    # Only the endpoints and resolvers the agent is configured with; the job
    # picks the level and cannot add endpoints.
    comptime AllowList = JobNetwork(_v=1)
    # Any address except what the agent always denies: the cloud metadata
    # range `169.254.0.0/16`, IPv6, and spoofed source addresses.
    comptime Open = JobNetwork(_v=2)

    @staticmethod
    def default() -> Self:
        """The default level, `None`."""
        return Self.None_

    def name(self) -> StaticString:
        """The text that names the level: `none`, `allow-list` or `open`."""
        if self == Self.None_:
            return "none"
        elif self == Self.AllowList:
            return "allow-list"
        return "open"

    def is_none(self) -> Bool:
        """Whether this is `JobNetwork.None_`, the level a field that is left
        out reads as."""
        return self == Self.None_

    @staticmethod
    def parse(text: String) raises UnknownJobNetwork -> Self:
        """The level named `text` (`none`, `allow-list` or `open`, in lower
        case, whole). Raises `UnknownJobNetwork` for any other text."""
        if text == "none":
            return Self.None_
        elif text == "allow-list":
            return Self.AllowList
        elif text == "open":
            return Self.Open
        raise UnknownJobNetwork(text.copy())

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
        """Writes the level's name."""
        writer.write(self.name())


@fieldwise_init
struct PortMap(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable):
    """A port a job declares: traffic to the host's port `host` is to reach
    the job's port `container`. Both are above zero; the agent wire refuses a
    start that breaks that (`JobSpec.validate`). A host port is the agent's to
    allow: its flags list the host ports a job may declare. Orders by `host`,
    then `container`."""

    # The host's port, from 1 to 65535.
    var host: UInt16
    # The job's port inside its container, from 1 to 65535.
    var container: UInt16

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.container == other.container

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.host != other.host:
            return self.host < other.host
        return self.container < other.container

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)
