# =============================================================================
# memory.mojo: what the scaler's shell keeps between ticks, and the cell that
# holds it.
#
# `Memory` is the shell's memory beside the step's `State` (whose records are the
# only part on disk): the provider's answers to the acquires and releases it ran,
# the hosts the registry refused to remove, the alerts it has raised, the queued
# jobs set aside for the machines launched for them, and the count of catalog
# fetches the last tick saw. A tick works on a copy of it and swaps the copy in
# when it is done, so a reader never waits for a provider's call: the lock of the
# cell is held only to copy the memory out and to put it back.
#
# The cell is shared by the scaler (`Scaler`) and by every `Reader`, a handle that
# answers the state, the count of failed saves and the launches whose call is out,
# which the status page and the checks read while a tick runs.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from js_scaler import AcquireResult, Millis, OrderedMap, ReleaseResult, State

from .in_flight import InFlight, Out
from .jobs import Reservations


struct Memory(Copyable, Movable):
    """What the shell keeps between ticks."""

    # What the last tick left: the records, why each pool launches nothing, what a
    # plan pool would launch.
    var state: State
    # The answers of the last tick's acquires, for the next step's input.
    var acquired: List[AcquireResult]
    # The answers of the last tick's releases, for the next step's input.
    var released: List[ReleaseResult]
    # The hosts of machines that are confirmed gone and that the registry still
    # holds (it refused to remove them), sorted; removed again at the start of
    # every tick.
    var unremoved: List[String]
    # Whether `unremoved` differs from what its file holds.
    var unremoved_dirty: Bool
    # Whether a write of the file failed in this tick: no other is tried in it, and
    # the failure is counted once.
    var unremoved_failed: Bool
    # The alerts that hold now, by key, with their text.
    var alerts: OrderedMap[String, String]
    # How many times the records or the file of unremoved hosts could not be
    # written.
    var save_errors: UInt64
    # The queued jobs set aside for the machines launched for them.
    var reserved: Reservations
    # The count of completed catalog fetches the last tick saw.
    var catalog_fetches: UInt64

    def __init__(out self, var state: State):
        self.state = state^
        self.acquired = List[AcquireResult]()
        self.released = List[ReleaseResult]()
        self.unremoved = List[String]()
        self.unremoved_dirty = False
        self.unremoved_failed = False
        self.alerts = OrderedMap[String, String]()
        self.save_errors = 0
        self.reserved = Reservations()
        self.catalog_fetches = 0


@fieldwise_init
struct Answers(Movable):
    """What a tick's calls answered, for the next tick's input."""

    var acquired: List[AcquireResult]
    var released: List[ReleaseResult]


@fieldwise_init
struct Snapshot(Copyable, Movable):
    """What the last tick finished with: its time and whether it vouched for the
    registry's view."""

    var registry_complete: Bool
    var now: Millis


struct Listen(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Where the scaler is with the provider's notice stream."""

    var _v: UInt8

    # Not open: the next tick asks for it.
    comptime Closed = Listen(_v=0)
    # The scaler holds it open.
    comptime Open = Listen(_v=1)
    # The provider sends no notices; it is not asked again.
    comptime Unsupported = Listen(_v=2)

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct Cell(Movable):
    """The memory and the last tick's snapshot, each behind a lock of its own, and
    the launches whose provider call is out."""

    var memory_mutex: SpinMutex
    var memory: Memory
    var last_mutex: SpinMutex
    var last: Optional[Snapshot]
    var in_flight: Out

    def __init__(out self, var memory: Memory):
        self.memory_mutex = SpinMutex()
        self.memory = memory^
        self.last_mutex = SpinMutex()
        self.last = Optional[Snapshot]()
        self.in_flight = Out()

    def memory_copy(mut self) -> Memory:
        """A copy of the memory."""
        self.memory_mutex.lock()
        var out = self.memory.copy()
        self.memory_mutex.unlock()
        return out^

    def swap_in(mut self, var memory: Memory):
        """Puts `memory` in place of the shell's."""
        self.memory_mutex.lock()
        self.memory = memory^
        self.memory_mutex.unlock()


struct Reader(Copyable, Movable):
    """A handle that reads what the scaler shows while a tick runs: the state, the
    count of failed saves and the launches whose call is out. None waits for a
    provider's call."""

    var _cell: ArcPointer[Cell]

    def __init__(out self, cell: ArcPointer[Cell]):
        self._cell = cell

    def state(self) -> State:
        """What the last tick left."""
        ref cell = self._cell[]
        cell.memory_mutex.lock()
        var out = cell.memory.state.copy()
        cell.memory_mutex.unlock()
        return out^

    def save_errors(self) -> UInt64:
        """How many times the records, or the file of hosts the registry refused
        to remove, could not be written."""
        ref cell = self._cell[]
        cell.memory_mutex.lock()
        var out = cell.memory.save_errors
        cell.memory_mutex.unlock()
        return out

    def in_flight(self) -> List[InFlight]:
        """The launches whose provider call is out now."""
        return self._cell[].in_flight.now()
