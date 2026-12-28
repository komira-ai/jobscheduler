# =============================================================================
# exclusive.mojo: a whole-node lease as the lifecycle holds it: the lease the
# server's replies name, and whether the host was found quiet for it.
#
# The port of `Hold` and `Quiet` of crates/js-agent/src/lifecycle/machine/
# exclusive.rs. A host held whole runs no run of another lease, and none of
# its own lease before it is ready; it is ready once nothing is held on it and
# the post-job checks of the host pass, and it stays ready for that lease.
#
# Differences from Rust: `Quiet` has no `Refused` (only the operator's
# readiness hook makes one, and the hook comes with the session's
# `exclusive.rs`, step J15). The `restore` answer after a lease ends comes
# with it too.
# =============================================================================


@fieldwise_init
struct Hold(Copyable, Movable):
    """The whole-node lease the host is held for."""

    # The lease.
    var lease: String
    # Whether the host was found quiet for it (or took over a run of it at a
    # restart).
    var ready: Bool
    # Whether the host took over a run of it at a restart: the consumer is
    # already using the host, so it is ready without its checks.
    var adopted: Bool


struct Quiet(Copyable, Movable, Equatable, Writable):
    """The lifecycle's answer to whether the host is quiet for its whole-node
    lease: ready, busy (something is held, or the question is about another
    lease), or unsafe (tainted, or the host's checks found something)."""

    var _v: UInt8
    # Why the host is unsafe; empty otherwise.
    var detail: String

    def __init__(out self, v: UInt8, var detail: String):
        """An answer of the given kind."""
        self._v = v
        self.detail = detail^

    @staticmethod
    def ready() -> Self:
        """The host is quiet for the lease."""
        return Self(0, String())

    @staticmethod
    def busy() -> Self:
        """Something is held on the host, or the question is not about the
        lease it is held for."""
        return Self(1, String())

    @staticmethod
    def unsafe(var detail: String) -> Self:
        """The host is not safe to hand over, for `detail`."""
        return Self(2, detail^)

    def is_ready(self) -> Bool:
        """Whether the host is quiet for the lease."""
        return self._v == 0

    def is_busy(self) -> Bool:
        """Whether the answer is busy."""
        return self._v == 1

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ready`, `busy` or `unsafe: <detail>`."""
        if self._v == 0:
            writer.write("ready")
        elif self._v == 1:
            writer.write("busy")
        else:
            writer.write("unsafe: ", self.detail)
