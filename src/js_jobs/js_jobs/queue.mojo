# =============================================================================
# queue.mojo: what a job's record keeps of why it waits
# (`docs/design/queue-status.md`): its queue code, with the detail for a person
# and when the code last changed, how many placement attempts it had, and its
# newest events, at most `MAX_JOB_EVENTS` of them with a count of those dropped
# (`QueueTrail`).
#
# The port of crates/js-jobs/src/queue.rs.
#
# The engine decides each `QueueNote` (`js_sched.queue_status`); the store
# applies it (`QueueTrail.apply`) at its own clock's time, in the transaction
# that writes the job.
#
# Differences from the Rust code:
# - A `QueueTrail` has private fields (`_code`, ...) read through the methods
#   of the same names, as in Rust. `QueueTrail()` is Rust's `Default`.
# - `QueueTrail.of_row` takes the code, the detail and the time the code
#   changed as three arguments where Rust takes them as a tuple.
# - `apply_all` and `changed_by` take a `List[QueueNote]`.
# - The events are a `List[JobEvent]`; `events()` returns a copy of it.
# =============================================================================

from js_state import StoreTime
from js_types import HostId, JobEventKind, QueueCode, QueueNote

from ._eq import _list_eq, _opt_eq

# The most events a job's record keeps: appending past it drops the oldest.
comptime MAX_JOB_EVENTS: Int = 32


@fieldwise_init
struct JobEvent(Copyable, Equatable, Movable):
    """One event of a job's history."""

    # When the store recorded it.
    var at: StoreTime
    # What happened.
    var kind: JobEventKind
    # Text for a person saying more.
    var detail: String
    # The host it names: the one the job was placed on, or sent back from.
    var host: Optional[HostId]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.at == other.at
            and self.kind == other.kind
            and self.detail == other.detail
            and _opt_eq(self.host, other.host)
        )


struct QueueTrail(Copyable, Equatable, Movable):
    """Why a job waits, and its history: see the module's banner. The default
    is a job that nothing has been recorded of, which is also what a row
    written before these fields reads as."""

    var _code: QueueCode
    var _detail: String
    var _since: Optional[StoreTime]
    var _attempts: UInt32
    var _events: List[JobEvent]
    var _dropped_events: UInt32

    def __init__(out self):
        """A trail nothing was recorded on: no code, detail, time, attempt or
        event."""
        self._code = QueueCode.Unspecified
        self._detail = String()
        self._since = Optional[StoreTime]()
        self._attempts = 0
        self._events = List[JobEvent]()
        self._dropped_events = 0

    @staticmethod
    def of_row(
        code: QueueCode,
        var detail: String,
        since: Optional[StoreTime],
        attempts: UInt32,
        var events: List[JobEvent],
        dropped_events: UInt32,
    ) -> Self:
        """A trail as a row holds it."""
        var trail = Self()
        trail._code = code
        trail._detail = detail^
        trail._since = since
        trail._attempts = attempts
        trail._events = events^
        trail._dropped_events = dropped_events
        return trail^

    def code(self) -> QueueCode:
        """The code the job shows: `QueueCode.Unspecified` while nothing was
        recorded."""
        return self._code

    def detail(self) -> String:
        """The detail of the code, for a person; empty while nothing was
        recorded."""
        return self._detail

    def since(self) -> Optional[StoreTime]:
        """When the code last changed; nothing while nothing was recorded. A
        change of the detail alone does not move it."""
        return self._since

    def attempts(self) -> UInt32:
        """How many placement attempts the job had: placements and refused
        acquires."""
        return self._attempts

    def events(self) -> List[JobEvent]:
        """The newest events, oldest first."""
        return self._events.copy()

    def dropped_events(self) -> UInt32:
        """How many older events were dropped to keep at most
        `MAX_JOB_EVENTS`."""
        return self._dropped_events

    def apply(mut self, note: QueueNote, at: StoreTime) -> Bool:
        """Applies `note` at `at`: the code and detail become the note's, and
        `since` becomes `at` only when the code changed; an attempt is counted
        (saturating); the note's event is appended, the oldest dropped and
        counted (saturating) while more than `MAX_JOB_EVENTS` are kept. Whether
        anything changed, so a caller writes nothing when it did not."""
        var before = self.copy()
        if note.code != self._code:
            self._code = note.code
            self._since = Optional[StoreTime](at)
        self._detail = note.detail
        if note.attempt and self._attempts != UInt32.MAX:
            self._attempts += 1
        if note.event:
            self._events.append(
                JobEvent(
                    at=at,
                    kind=note.event.value(),
                    detail=note.detail,
                    host=note.host.copy(),
                )
            )
            var over = len(self._events) - MAX_JOB_EVENTS
            if over < 0:
                over = 0
            var kept = List[JobEvent]()
            for i in range(over, len(self._events)):
                kept.append(self._events[i].copy())
            self._events = kept^
            var counted = UInt64(over)
            if counted > UInt64(UInt32.MAX):
                counted = UInt64(UInt32.MAX)
            var total = UInt64(self._dropped_events) + counted
            if total > UInt64(UInt32.MAX):
                total = UInt64(UInt32.MAX)
            self._dropped_events = UInt32(total)
        return not (self == before)

    def apply_all(mut self, notes: List[QueueNote], at: StoreTime) -> Bool:
        """Applies `notes` in order at `at` (`apply`), and whether the trail is
        now other than it was."""
        var before = self.copy()
        for i in range(len(notes)):
            _ = self.apply(notes[i], at)
        return not (self == before)

    def changed_by(self, notes: List[QueueNote]) -> Bool:
        """Whether applying `notes` in order would change this trail: what a
        pass checks against the job it read, so a job whose status stands is
        not read or written again."""
        var at = StoreTime.ZERO
        if self._since:
            at = self._since.value()
        var scratch = self.copy()
        return scratch.apply_all(notes, at)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._code == other._code
            and self._detail == other._detail
            and _opt_eq(self._since, other._since)
            and self._attempts == other._attempts
            and _list_eq(self._events, other._events)
            and self._dropped_events == other._dropped_events
        )
