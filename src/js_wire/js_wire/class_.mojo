# =============================================================================
# class_.mojo: the two classes a job start carries beside its network level
# and its trees.
#
# The port of crates/js-agent-wire/src/class.rs (`class` is a Mojo keyword, so
# the module is `class_`). Which allow-list a job at the level `allow-list`
# reaches (`EgressClass`), and whether the client that submitted the job is
# trusted (`PrincipalClass`), which the agent hands to the node-local providers
# of the job's trees. The server sets both from the client the job's token
# named; a request never names either. Serde reads each as its kebab-case text;
# any other text is a decode error. Both are optional on a start: the
# containing struct reads them with `opt_*` and leaves a none out.
# =============================================================================

from json import JsonValue

from .codec import DecodeError, read_string, unknown_variant, write_string

# The capability an agent reports, with the value `yes`, when it keeps the
# allow-list of the class `target` apart from the host's
# (`--egress-target-allow`) and so reads a start's `egress_class`. An agent that
# predates the field ignores it and would give a `target` job the host's list,
# so a server sends a `target` job at the level `allow-list` only to a host that
# reports it.
comptime EGRESS_TARGET_CAPABILITY: StaticString = "egress-target"


@fieldwise_init
struct EgressClass(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Which allow-list a job at the level `allow-list` reaches, when not the
    host's. A job at another level reaches what its level gives whatever its
    class. An unknown value fails to decode (inside a reply, that one start
    reads as `Command.Unknown`), so an agent never runs a job with a list it
    did not name."""

    var _v: UInt8

    # A build target's job: the endpoints of the agent's
    # `--egress-target-allow` and its resolvers, and nothing of the host's
    # `--egress-allow`. With no such flag, nothing.
    comptime Target = EgressClass(_v=0)

    def name(self) -> StaticString:
        """The wire text: `target`."""
        return "target"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `"target"`; any other text, or a value that is not a string,
        is a decode error."""
        var text = read_string(v, "EgressClass")
        if text == "target":
            return Self.Target
        raise unknown_variant("EgressClass", text)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Debug` text: `Target`."""
        writer.write("Target")


@fieldwise_init
struct PrincipalClass(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether the client that submitted a job is trusted, as the server's
    configuration says of it (`[[client]] trusted`). The agent passes it to the
    providers of the job's trees as the principal class of each source, so a
    provider can keep what an untrusted job writes apart from what a trusted
    one writes. An unknown value fails to decode, as for `EgressClass`."""

    var _v: UInt8

    # A client the configuration marks trusted (the trunk and the merge
    # queue).
    comptime Trusted = PrincipalClass(_v=0)
    # Any other client.
    comptime Untrusted = PrincipalClass(_v=1)

    def name(self) -> StaticString:
        """The wire text: `trusted` or `untrusted`."""
        if self == Self.Trusted:
            return "trusted"
        return "untrusted"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `"trusted"` or `"untrusted"`; any other text, or a value that
        is not a string, is a decode error."""
        var text = read_string(v, "PrincipalClass")
        if text == "trusted":
            return Self.Trusted
        elif text == "untrusted":
            return Self.Untrusted
        raise unknown_variant("PrincipalClass", text)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Debug` text: `Trusted` or `Untrusted`."""
        if self == Self.Trusted:
            writer.write("Trusted")
        else:
            writer.write("Untrusted")
