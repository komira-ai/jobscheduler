# =============================================================================
# exclusive.mojo: a whole-node lease as the lifecycle holds it: the lease the
# server's replies name, and whether the host was found quiet for it.
#
# The port of `Hold` and `Quiet` of crates/js-agent/src/lifecycle/machine/
# exclusive.rs. A host held whole runs no run of another lease, and none of
# its own lease before it is ready; it is ready once nothing is held on it and
# the post-job checks of the host pass, and it stays ready for that lease.
#
# `Quiet.refused` is the operator's readiness hook refusing the host (the
# typed code and the detail of js_agent_core.readiness); the lifecycle itself
# makes none, and a worker that holds the answer passes it on whole.
#
# Not ported: the `restore` answer after a lease ends.
# =============================================================================

from js_wire import RefusalReason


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
    lease), unsafe (tainted, or the host's checks found something), or
    refused (the operator's readiness hook refused it, with a typed code)."""

    var _v: UInt8
    # Why the host is unsafe or refused; empty otherwise.
    var detail: String
    # The code of a refusal; `SetupFailed` for any other answer.
    var _code: RefusalReason

    def __init__(out self, v: UInt8, var detail: String, code: RefusalReason = RefusalReason.SetupFailed):
        """An answer of the given kind."""
        self._v = v
        self.detail = detail^
        self._code = code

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

    @staticmethod
    def refused(code: RefusalReason, var detail: String) -> Self:
        """The readiness hook refused the host, with `code` and `detail`."""
        return Self(3, detail^, code)

    def is_ready(self) -> Bool:
        """Whether the host is quiet for the lease."""
        return self._v == 0

    def is_busy(self) -> Bool:
        """Whether the answer is busy."""
        return self._v == 1

    def is_refused(self) -> Bool:
        """Whether the readiness hook refused the host."""
        return self._v == 3

    def refusal_code(self) -> RefusalReason:
        """The code of a refusal; `SetupFailed` for an answer that is not
        one."""
        return self._code

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v and self.detail == other.detail and self._code == other._code

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ready`, `busy`, `unsafe: <detail>` or `refused <code>:
        <detail>`."""
        if self._v == 0:
            writer.write("ready")
        elif self._v == 1:
            writer.write("busy")
        elif self._v == 2:
            writer.write("unsafe: ", self.detail)
        else:
            writer.write("refused ", self._code, ": ", self.detail)
