# =============================================================================
# gate.mojo: how far the start of the server has come, as `GET /readyz` says it.
#
# The port of the `Phase` and the answers of crates/js-lease-server/src/ready.rs:
#
#   | phase    | status | body       |
#   |----------|--------|------------|
#   | starting | 503    | `starting` |
#   | ready    | 200    | `ready`    |
#   | draining | 503    | `draining` |
#
# Differences from the Rust code:
# - there is no `Waiting` phase (the server waiting for another process to give
#   up a SQLite store's writer lock): this program opens no store, so it never
#   waits for one;
# - `GET /readyz/sizes` answers `nothing to teach`, the answer of a server that
#   keeps no job tables (this program keeps none), in every phase.
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI64


struct Phase(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """How far the start of the server has come."""

    var _v: Int64

    comptime Starting = Phase(Int64(0))
    """The listeners are being bound."""
    comptime Ready = Phase(Int64(1))
    """Every listener is bound and serving."""
    comptime Draining = Phase(Int64(2))
    """The server is stopping."""

    def __init__(out self, v: Int64):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct Reply(Copyable, Movable):
    """The status and the body of an answer."""

    var status: Int
    """The HTTP status."""
    var body: String
    """The body, plain text."""


def phase_reply(phase: Phase) -> Reply:
    """What `GET /readyz` answers in `phase`."""
    if phase == Phase.Ready:
        return Reply(200, String("ready"))
    if phase == Phase.Draining:
        return Reply(503, String("draining"))
    return Reply(503, String("starting"))


def sizes_reply() -> Reply:
    """What `GET /readyz/sizes` answers: the server keeps no job tables, so
    there are no sizes to teach."""
    return Reply(200, String("nothing to teach"))


struct Gate(Copyable, Movable):
    """The phase the readiness route answers. A copy shares the phase, so the
    start and the stop of the server set what the route reads."""

    var _cell: ArcPointer[AtomicI64]

    def __init__(out self, first: Phase):
        """A gate in the phase `first`."""
        self._cell = ArcPointer[AtomicI64](AtomicI64(first._v))

    def set(self, phase: Phase):
        """Moves the gate to `phase`."""
        self._cell[].store(phase._v)

    def phase(self) -> Phase:
        """The phase the gate is in."""
        return Phase(self._cell[].load())
