# =============================================================================
# mode.mojo: how machines launched for a pool reach the service, and what a
# mode adds to one launch.
#
# The port of `LaunchCtx`, `Contribution` and `NetworkMode` of `mod.rs` of
# `crates/js-lease-server/src/network`. A provider does not implement a mode
# and does not see one. A mode contributes boot steps and a per-launch secret
# (`prepare` and `describe`); `check` and `forget` are lifecycle hooks of the
# service and are part of no plan. A copy of a mode is the same mode: it shares
# its state.
# =============================================================================

from js_elastic import BootStep, HostName, Secret, SlotName

from .error import NetworkError


struct LaunchCtx(Copyable, Movable):
    """What a mode is told about the launch it contributes to."""

    # The pool the machine is for.
    var pool: String
    # The machine's name.
    var host: HostName
    # How long a secret minted for this launch stays valid, in nanoseconds.
    var valid_for_ns: UInt64

    def __init__(out self, var pool: String, var host: HostName, valid_for_ns: UInt64):
        self.pool = pool^
        self.host = host^
        self.valid_for_ns = valid_for_ns


struct SlotSecret(Movable):
    """A secret and the slot of a plan that names it (a `Secret` cannot be
    copied)."""

    # The slot the steps name.
    var slot: SlotName
    # The secret.
    var secret: Secret

    def __init__(out self, var slot: SlotName, var secret: Secret):
        self.slot = slot^
        self.secret = secret^


struct Contribution(Movable, Writable):
    """What a mode adds to one launch's plan. Written with the steps and the
    slot of each secret, and `***` for the secret."""

    # Boot steps, in order. They name secrets by slot, never hold them.
    var steps: List[BootStep]
    # The secrets those steps name, by slot.
    var secrets: List[SlotSecret]

    def __init__(out self, var steps: List[BootStep], var secrets: List[SlotSecret]):
        self.steps = steps^
        self.secrets = secrets^

    @staticmethod
    def empty() -> Self:
        """A contribution of nothing."""
        return Self(List[BootStep](), List[SlotSecret]())

    def write_to(self, mut writer: Some[Writer]):
        """Writes the steps and `(slot, ***)` for each secret."""
        writer.write("Contribution { steps: [")
        for i in range(len(self.steps)):
            if i > 0:
                writer.write(", ")
            writer.write(self.steps[i])
        writer.write("], secrets: [")
        for i in range(len(self.secrets)):
            if i > 0:
                writer.write(", ")
            writer.write("(", self.secrets[i].slot, ", ", self.secrets[i].secret, ")")
        writer.write("] }")


trait NetworkMode(Copyable, Movable, Deinitable):
    """How machines launched for a pool reach the service."""

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        """The contribution to the plan of one launch, with its secret minted
        now. Never called in plan mode, where a dry run creates nothing.
        Raises when the secret cannot be had; the launch is then not made."""
        ...

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        """The same steps as `prepare` with their secret slots empty, for plan
        mode and the status page. Creates nothing."""
        ...

    def check(self) raises NetworkError:
        """Whether the mode can issue what a launch needs. Creates nothing.
        Raises naming what is wrong."""
        ...

    def forget(self, host: HostName) raises NetworkError:
        """Cleans up after `host` is released. Best effort with a bounded
        number of tries. Raises when the cleanup did not happen; the release
        goes on without it."""
        ...
