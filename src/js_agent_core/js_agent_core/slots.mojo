# =============================================================================
# slots.mojo: the run slots of the host: a fixed number, each free, held by a
# run from its admission until its cleanup passed, or quarantined after a check
# found something (never freed by this process).
#
# The port of `Slots` (crates/js-agent/src/lifecycle/machine/slots.rs). The
# count is fixed when the lifecycle is made (`SLOTS`), so the table never
# grows.
#
# Differences from Rust: one state byte per slot in place of the three Rust
# sets; the parked state of the scratch quota (which the quota of step J19
# parks a slot in) is not here.
# =============================================================================


comptime SLOTS: UInt32 = 4096
"""The slots of a host: as many runs as a heartbeat can list."""

comptime _FREE: UInt8 = 0
comptime _HELD: UInt8 = 1
comptime _QUARANTINED: UInt8 = 2


struct Slots(Copyable, Movable):
    """The state of each slot, made once at a fixed count."""

    var _state: List[UInt8]

    def __init__(out self, count: UInt32):
        """`count` slots, all free."""
        self._state = List[UInt8](length=Int(count), fill=_FREE)

    def count(self) -> UInt32:
        """How many slots there are."""
        return UInt32(len(self._state))

    def is_free(self, slot: UInt32) -> Bool:
        """Whether `slot` exists and is free."""
        return Int(slot) < len(self._state) and self._state[Int(slot)] == _FREE

    def has_room(self) -> Bool:
        """Whether a slot is free."""
        return Bool(self._lowest())

    def _lowest(self) -> Optional[UInt32]:
        for i in range(len(self._state)):
            if self._state[i] == _FREE:
                return UInt32(i)
        return None

    def take(mut self) -> Optional[UInt32]:
        """Holds the lowest free slot and returns it; none when every slot is
        taken."""
        var slot = self._lowest()
        if slot:
            self._state[Int(slot.value())] = _HELD
        return slot

    def hold(mut self, slot: UInt32) -> Bool:
        """Holds `slot` (a run taken over at the start); false when it is not
        free."""
        if not self.is_free(slot):
            return False
        self._state[Int(slot)] = _HELD
        return True

    def release(mut self, slot: UInt32):
        """Frees a held slot; a quarantined one stays quarantined."""
        if Int(slot) < len(self._state) and self._state[Int(slot)] == _HELD:
            self._state[Int(slot)] = _FREE

    def quarantine(mut self, slot: UInt32):
        """Takes `slot` out of use for the life of the process."""
        if Int(slot) < len(self._state):
            self._state[Int(slot)] = _QUARANTINED

    def held(self) -> List[UInt32]:
        """The held slots, ascending."""
        return self._in(_HELD)

    def quarantined(self) -> List[UInt32]:
        """The quarantined slots, ascending."""
        return self._in(_QUARANTINED)

    def _in(self, state: UInt8) -> List[UInt32]:
        var out = List[UInt32]()
        for i in range(len(self._state)):
            if self._state[i] == state:
                out.append(UInt32(i))
        return out^
