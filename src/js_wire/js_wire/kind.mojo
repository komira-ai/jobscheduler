# =============================================================================
# kind.mojo: what a job start runs in.
#
# The port of crates/js-agent-wire/src/kind.rs. `StartKind` is the `kind` of a
# `JobStartSpec`. Serde reads it as the snake_case text of the variant; any
# other text (an empty one too) is a decode error, so an agent never runs a
# start in something it cannot name. An absent `kind` is `StartKind.Action`:
# the containing struct reads it with `StartKind.default()` and leaves it out
# when `is_action`.
# =============================================================================

from json import JsonValue

from .codec import DecodeError, read_string, unknown_variant, write_string


@fieldwise_init
struct StartKind(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a job start runs in. An absent `kind` is `StartKind.Action`, so a
    start of a server that predates the field reads as it did; an unknown
    value fails to decode (inside a reply, that one start reads as
    `Command.Unknown`), so an agent never runs a start in something it cannot
    name.

    The spellings are the lease kinds' (`js_types.sched.LeaseKind.name`). An
    agent that predates the field ignores it and would run a VM start as an
    action, so a server sends `vm` only to a host whose hello reports the
    capability `vm.slots` and lists the start's image under `vm.image`."""

    var _v: UInt8

    # The agent's own runtime: a container, or a native program on a Mac. The
    # default.
    comptime Action = StartKind(_v=0)
    # A fresh VM of its own (macOS on a Mac, the store's guest image on
    # Linux), cloned for the start and destroyed when it ends. The start's
    # `image` names the guest image (`<name>@sha256:<hex>`, as the host's
    # hello reports it in `vm.image`).
    comptime Vm = StartKind(_v=1)

    @staticmethod
    def default() -> Self:
        """The kind an absent member reads as, `Action`."""
        return Self.Action

    def is_action(self) -> Bool:
        """Whether this is `Action`, which a start leaves out."""
        return self == Self.Action

    def name(self) -> StaticString:
        """The wire text: `action` or `vm`."""
        if self == Self.Action:
            return "action"
        return "vm"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `"action"` or `"vm"`; any other text, or a value that is not
        a string, is a decode error."""
        var text = read_string(v, "StartKind")
        if text == "action":
            return Self.Action
        elif text == "vm":
            return Self.Vm
        raise unknown_variant("StartKind", text)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Debug` text: `Action` or `Vm`."""
        if self == Self.Action:
            writer.write("Action")
        else:
            writer.write("Vm")
