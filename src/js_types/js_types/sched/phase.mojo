# =============================================================================
# phase.mojo: a node's phase: what it is doing besides running leases.
#
# The port of `js_types::sched::phase` (crates/js-types/src/sched/phase.rs).
#
# `NodePhase` carries two payload fields, each meaningful only for the
# variants named: `lease` (`Preparing` and `Restoring`) and `value`
# (`Quarantined`, the reason). In the other variants they hold a neutral value
# (lease 0.0, empty text). `write_to` writes the Rust `Debug` text.
# =============================================================================

from .._debug import debug_quoted
from .lease import LeaseId

comptime _SERVING: UInt8 = 0
comptime _PREPARING: UInt8 = 1
comptime _RESTORING: UInt8 = 2
comptime _QUARANTINED: UInt8 = 3
comptime _MEMORY_PRESSURE: UInt8 = 4
comptime _DRAINING: UInt8 = 5


struct NodePhase(Copyable, Movable, Equatable, Writable):
    """What a worker says it is doing besides running leases: the `phase` of
    its `Hello`. The scheduler offers a worker a lease only while it is
    `Serving`."""

    var _tag: UInt8
    # The whole-machine lease of `Preparing` and `Restoring`; meaningless in
    # the other variants.
    var lease: LeaseId
    # The reason of `Quarantined`; meaningless in the other variants.
    var value: String

    def __init__(out self, tag: UInt8, lease: LeaseId, var value: String):
        self._tag = tag
        self.lease = lease
        self.value = value^

    @staticmethod
    def default() -> Self:
        """The default phase, `Serving`."""
        return Self.Serving()

    @staticmethod
    def Serving() -> Self:
        """It takes leases."""
        return Self(_SERVING, LeaseId.new(0, 0), String(""))

    @staticmethod
    def Preparing(lease: LeaseId) -> Self:
        """It switches the GUI session to the user of this whole-machine
        lease, which it holds, then runs the lease's action there. The switch
        restarts the daemon: the scheduler keeps the lease while the worker is
        silent for up to its session switch grace (a fence setting of the
        scheduler core), and sends its `Start` again to the session that names
        it after the restart."""
        return Self(_PREPARING, lease, String(""))

    @staticmethod
    def Restoring(lease: LeaseId) -> Self:
        """It switches the session back after this whole-machine lease's
        action ended, or after the daemon restarted while the action ran (its
        processes are killed and the lease fails: its result is lost; it is
        never run again), and cleans up; the lease's result is sent when it is
        done. Kept like `Preparing`."""
        return Self(_RESTORING, lease, String(""))

    @staticmethod
    def Quarantined(var reason: String) -> Self:
        """Its cleanup failed, and why. It takes no lease until an operator
        repairs it."""
        return Self(_QUARANTINED, LeaseId.new(0, 0), reason^)

    @staticmethod
    def MemoryPressure() -> Self:
        """Its memory is under pressure (the kernel's memory stall time is
        above the daemon's `--memory-pressure-pause-percent`) while it holds
        leases: it takes no new lease until the pressure falls, and keeps the
        ones it runs. It says so only while it holds one, so it is never left
        paused with nothing running."""
        return Self(_MEMORY_PRESSURE, LeaseId.new(0, 0), String(""))

    @staticmethod
    def Draining() -> Self:
        """The daemon was told to stop and drains: it takes no new lease, runs
        the ones it holds to their end, reports them and waits for their
        acknowledgements, then exits. The scheduler keeps its leases while it
        heartbeats, as for any phase that takes no lease."""
        return Self(_DRAINING, LeaseId.new(0, 0), String(""))

    def is_serving(self) -> Bool:
        """Whether this is `Serving`."""
        return self._tag == _SERVING

    def is_preparing(self) -> Bool:
        """Whether this is `Preparing`."""
        return self._tag == _PREPARING

    def is_restoring(self) -> Bool:
        """Whether this is `Restoring`."""
        return self._tag == _RESTORING

    def is_quarantined(self) -> Bool:
        """Whether this is `Quarantined`."""
        return self._tag == _QUARANTINED

    def is_memory_pressure(self) -> Bool:
        """Whether this is `MemoryPressure`."""
        return self._tag == _MEMORY_PRESSURE

    def is_draining(self) -> Bool:
        """Whether this is `Draining`."""
        return self._tag == _DRAINING

    def switching(self) -> Optional[LeaseId]:
        """The whole-machine lease whose session switch is under way, if any."""
        if self._tag == _PREPARING or self._tag == _RESTORING:
            return Optional[LeaseId](self.lease)
        return Optional[LeaseId]()

    def name(self) -> StaticString:
        """The phase as an operator reads it: `serving`, `preparing`,
        `restoring`, `quarantined`, `memory_pressure` or `draining`."""
        if self._tag == _SERVING:
            return "serving"
        elif self._tag == _PREPARING:
            return "preparing"
        elif self._tag == _RESTORING:
            return "restoring"
        elif self._tag == _QUARANTINED:
            return "quarantined"
        elif self._tag == _MEMORY_PRESSURE:
            return "memory_pressure"
        return "draining"

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _PREPARING or self._tag == _RESTORING:
            return self.lease == other.lease
        if self._tag == _QUARANTINED:
            return self.value == other.value
        return True

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Debug` text: `Serving`, `Preparing(LeaseId {
        term: 3, seq: 9 })`, `Quarantined("why")`, and so on."""
        if self._tag == _PREPARING or self._tag == _RESTORING:
            var variant = String("Preparing")
            if self._tag == _RESTORING:
                variant = String("Restoring")
            writer.write(
                variant,
                "(LeaseId { term: ",
                self.lease.term,
                ", seq: ",
                self.lease.seq,
                " })",
            )
        elif self._tag == _QUARANTINED:
            writer.write("Quarantined(", debug_quoted(self.value), ")")
        elif self._tag == _SERVING:
            writer.write("Serving")
        elif self._tag == _MEMORY_PRESSURE:
            writer.write("MemoryPressure")
        else:
            writer.write("Draining")
