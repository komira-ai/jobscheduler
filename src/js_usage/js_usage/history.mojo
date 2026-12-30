# =============================================================================
# history.mojo: the record of every ended allocation: the values of one row
# (`EndedRow` and what it holds), its keys, the log an allocation's end is handed
# to, and the cursor and query of a listing.
#
# The port of the types of crates/js-usage/src/history.rs and of
# crates/js-usage/src/history/page.rs. One state-store row per allocation is
# kept under `usage/ended/<ended-at>/<id>`, the end in milliseconds since the
# Unix epoch on the registry's clock, zero-padded to 20 digits so that a bytewise
# scan is in time order, and the `AllocationId` (until allocations have job ids,
# the lease id's decimal text). Beside each row, `usage/ended-id/<id>` holds the
# row's key, and both are written in one transaction only if both are absent: an
# allocation recorded once is not recorded again, whatever end a later write gives
# it. The stored form of a row is in `js_usage.history_row`, the reading and
# writing of rows in `js_usage.ended_history`.
#
# Differences from the Rust code:
# - A Rust enum with no payload (`EndedReason`, `OutcomeState`, `OutcomeReason`,
#   `DrainOutcome`) is a struct holding a tag, with one `comptime` value per
#   variant (`EndedReason.Released`), its stored `name()`, `from_name` and `all()`
#   (Rust's `REASONS`, `OUTCOME_STATES`, `OUTCOME_REASONS` and `DRAINS`).
# - `EndedRow` has no struct-update syntax; a copy is changed field by field.
# - `ended_writes` (in `js_usage.history_row`, next to the encoding it uses)
#   answers a list of two `KeyedBytes` (Rust's array of pairs): the index entry
#   first, then the row.
# - `AllocationLog.ended` takes the row by reference and the log copies what it
#   keeps; there are no threads in the trait (`Send + Sync` is not expressible).
# - `NonZeroUsize` limits are `Int`s that read as 1 when below 1.
# =============================================================================

from js_types import CpuSeries, HostId, LeaseId, MemorySeries, Prediction

from ._eq import _opt_eq
from ._text import zero_padded
from .key import ProfileKey

# The key prefix of every ended-allocation row.
comptime ENDED_PREFIX: String = "usage/ended/"

# The key prefix of the index of the allocations recorded: `usage/ended-id/<id>`
# holds the key of the allocation's row.
comptime ENDED_ID_PREFIX: String = "usage/ended-id/"

# The longest an `AllocationId` may be, in bytes.
comptime MAX_ALLOCATION_ID_LEN: Int = 63

# The digits of the end in a row's key.
comptime END_DIGITS: Int = 20


@fieldwise_init
struct BadAllocationId(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a string is not an `AllocationId`."""

    var _v: UInt8

    # The only way a string is not an id.
    comptime Bad = BadAllocationId(_v=0)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text."""
        writer.write(
            "an allocation id is 1 to ",
            MAX_ALLOCATION_ID_LEN,
            " bytes of [a-z0-9._-]",
        )


def _id_byte(b: UInt8) -> Bool:
    """Whether `b` is one of `a-z`, `0-9`, `.`, `_`, `-`."""
    return (
        (b >= 0x61 and b <= 0x7A)
        or (b >= 0x30 and b <= 0x39)
        or b == 0x2E
        or b == 0x5F
        or b == 0x2D
    )


struct AllocationId(Copyable, Movable, Equatable, Comparable, Writable):
    """What an ended allocation is named by in its row and its key: 1 to 63 bytes
    of `[a-z0-9._-]`, the alphabet of a job id, so it is one state-store key
    component."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked.copy()

    @staticmethod
    def parse(text: String) raises BadAllocationId -> Self:
        """The id named `text`. Raises `BadAllocationId` when `text` is empty,
        longer than `MAX_ALLOCATION_ID_LEN` bytes or holds a byte outside
        `[a-z0-9._-]`."""
        var bytes = text.as_bytes()
        if len(bytes) < 1 or len(bytes) > MAX_ALLOCATION_ID_LEN:
            raise BadAllocationId.Bad
        for i in range(len(bytes)):
            if not _id_byte(bytes[i]):
                raise BadAllocationId.Bad
        return Self(_checked=text)

    @staticmethod
    def of_lease(lease: LeaseId) -> Self:
        """The id of the allocation a lease's booking is: the lease id's decimal
        text (`<term>-<sequence>`), until allocations have job ids."""
        return Self(_checked=String(lease))

    def as_str(self) -> String:
        """The id as text."""
        return self._v.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id."""
        writer.write(self._v)


@fieldwise_init
struct EndedReason(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why an allocation ended, as far as the code that ended it can tell; the
    row stores the stable `name`."""

    var _v: UInt8

    # The allocation was given back, or ended for a cause its writer cannot tell
    # apart.
    comptime Released = EndedReason(_v=0)
    # The lease's time to live ran out.
    comptime Expired = EndedReason(_v=1)
    # The host was lost (silent past the grace) when the allocation ended.
    comptime Lost = EndedReason(_v=2)
    # A whole-node request was cancelled while it waited for a host: nothing was
    # booked.
    comptime CancelledWhileWaiting = EndedReason(_v=3)
    # The work never started on the host (a whole-node prepare that failed).
    comptime FailedToStart = EndedReason(_v=4)
    # The allocation ended at or after the latest end its wall limit allows.
    comptime StoppedAtWallLimit = EndedReason(_v=5)

    @staticmethod
    def all() -> List[EndedReason]:
        """Every reason, in the order of the enum."""
        var out = List[EndedReason]()
        for i in range(6):
            out.append(EndedReason(_v=UInt8(i)))
        return out^

    def name(self) -> String:
        """The name the row stores; it never changes once released."""
        if self._v == 0:
            return "released"
        if self._v == 1:
            return "expired"
        if self._v == 2:
            return "lost"
        if self._v == 3:
            return "cancelled-while-waiting"
        if self._v == 4:
            return "failed-to-start"
        return "stopped-at-wall-limit"

    @staticmethod
    def from_name(name: String) -> Optional[EndedReason]:
        """The reason named `name`, or empty for a name this build does not
        know."""
        var every = Self.all()
        for i in range(len(every)):
            if every[i].name() == name:
                return Optional[EndedReason](every[i])
        return Optional[EndedReason]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the stored name."""
        writer.write(self.name())


@fieldwise_init
struct OutcomeState(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The state an attempt ended in."""

    var _v: UInt8

    # Its process exited 0.
    comptime Succeeded = OutcomeState(_v=0)
    # It exited nonzero, or was stopped at its wall limit or for memory.
    comptime Failed = OutcomeState(_v=1)
    # The client cancelled it.
    comptime Cancelled = OutcomeState(_v=2)
    # Its host was lost: it ended without a result.
    comptime Lost = OutcomeState(_v=3)
    # It did not get to run.
    comptime FailedToStart = OutcomeState(_v=4)

    @staticmethod
    def all() -> List[OutcomeState]:
        """Every outcome state, in the order of the enum."""
        var out = List[OutcomeState]()
        for i in range(5):
            out.append(OutcomeState(_v=UInt8(i)))
        return out^

    def name(self) -> String:
        """The name the row stores; it never changes once released."""
        if self._v == 0:
            return "succeeded"
        if self._v == 1:
            return "failed"
        if self._v == 2:
            return "cancelled"
        if self._v == 3:
            return "lost"
        return "failed-to-start"

    @staticmethod
    def from_name(name: String) -> Optional[OutcomeState]:
        """The state named `name`, or empty for a name this build does not
        know."""
        var every = Self.all()
        for i in range(len(every)):
            if every[i].name() == name:
                return Optional[OutcomeState](every[i])
        return Optional[OutcomeState]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the stored name."""
        writer.write(self.name())


@fieldwise_init
struct OutcomeReason(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The reason an attempt's result gives for its end."""

    var _v: UInt8

    # Its process exited by itself.
    comptime Exit = OutcomeReason(_v=0)
    # It was stopped at its wall limit.
    comptime WallLimit = OutcomeReason(_v=1)
    # It was stopped for its own memory.
    comptime Memory = OutcomeReason(_v=2)
    # The client cancelled it.
    comptime Cancelled = OutcomeReason(_v=3)
    # A host path or host port it named failed while it ran.
    comptime InputFailed = OutcomeReason(_v=4)
    # The kernel ended it because its host ran short of memory.
    comptime HostMemory = OutcomeReason(_v=5)

    @staticmethod
    def all() -> List[OutcomeReason]:
        """Every outcome reason, in the order of the enum."""
        var out = List[OutcomeReason]()
        for i in range(6):
            out.append(OutcomeReason(_v=UInt8(i)))
        return out^

    def name(self) -> String:
        """The name the row stores; it never changes once released."""
        if self._v == 0:
            return "exit"
        if self._v == 1:
            return "wall-limit"
        if self._v == 2:
            return "memory"
        if self._v == 3:
            return "cancelled"
        if self._v == 4:
            return "input-failed"
        return "host-memory"

    @staticmethod
    def from_name(name: String) -> Optional[OutcomeReason]:
        """The reason named `name`, or empty for a name this build does not
        know."""
        var every = Self.all()
        for i in range(len(every)):
            if every[i].name() == name:
                return Optional[OutcomeReason](every[i])
        return Optional[OutcomeReason]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the stored name."""
        writer.write(self.name())


@fieldwise_init
struct JobOutcome(Copyable, Movable, Equatable, Writable):
    """How the attempt an allocation booked for ended, as the job's record said
    when the allocation was freed: the state the attempt ended in and the reason
    its result gives. The row stores the stable names of both."""

    # The state the attempt ended in.
    var state: OutcomeState
    # The reason the attempt's result gives; empty for an attempt without a
    # result (one lost, or that failed to start) and for a reason this build
    # does not know.
    var reason: Optional[OutcomeReason]

    def __eq__(self, other: Self) -> Bool:
        return self.state == other.state and _opt_eq(self.reason, other.reason)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `JobOutcome { state: .., reason: .. }`."""
        writer.write("JobOutcome { state: ", self.state, ", reason: ")
        if self.reason:
            writer.write(self.reason.value())
        else:
            writer.write("None")
        writer.write(" }")


@fieldwise_init
struct DrainOutcome(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What became of the host a whole-node request had set aside for it (its
    mark), as far as the allocation's writer saw it; the row stores the stable
    `name`."""

    var _v: UInt8

    # Not a whole-node request: an ordinary lease is placed on arrival and drains
    # nothing.
    comptime None_ = DrainOutcome(_v=0)
    # A whole-node request that held no mark: it was placed on a host that needed
    # no drain, or it was cancelled before any host was set aside for it.
    comptime NoMark = DrainOutcome(_v=1)
    # A whole-node request placed on the host its mark set aside: the mark held
    # to the end.
    comptime MarkHeld = DrainOutcome(_v=2)
    # A whole-node request whose mark was dropped: it held a mark at some time
    # while it waited, or gave a host up, and did not start on the host its mark
    # set aside (it started elsewhere, or was cancelled).
    comptime MarkDropped = DrainOutcome(_v=3)
    # A whole-node allocation put back after a restart: what its request went
    # through was not kept.
    comptime Unknown = DrainOutcome(_v=4)

    @staticmethod
    def all() -> List[DrainOutcome]:
        """Every drain outcome, in the order of the enum."""
        var out = List[DrainOutcome]()
        for i in range(5):
            out.append(DrainOutcome(_v=UInt8(i)))
        return out^

    def name(self) -> String:
        """The name the row stores; it never changes once released."""
        if self._v == 0:
            return "none"
        if self._v == 1:
            return "no-mark"
        if self._v == 2:
            return "mark-held"
        if self._v == 3:
            return "mark-dropped"
        return "unknown"

    @staticmethod
    def from_name(name: String) -> Optional[DrainOutcome]:
        """The outcome named `name`, or empty for a name this build does not
        know."""
        var every = Self.all()
        for i in range(len(every)):
            if every[i].name() == name:
                return Optional[DrainOutcome](every[i])
        return Optional[DrainOutcome]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the stored name."""
        writer.write(self.name())


@fieldwise_init
struct Booked(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What an allocation booked on its host."""

    # Whether it booked the whole host, whatever the figures below add up to.
    var whole_host: Bool
    # The CPU it booked, in thousandths of a core.
    var cpu_milli: UInt64
    # The memory it booked, in bytes.
    var memory_bytes: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.whole_host == other.whole_host
            and self.cpu_milli == other.cpu_milli
            and self.memory_bytes == other.memory_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Booked { .. }` with its three fields."""
        writer.write(
            "Booked { whole_host: ",
            self.whole_host,
            ", cpu_milli: ",
            self.cpu_milli,
            ", memory_bytes: ",
            self.memory_bytes,
            " }",
        )


@fieldwise_init
struct Used(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What an allocation was measured to use, over the minutes measured: the
    highest minute of CPU and of working set, and the CPU averaged over the
    minutes."""

    # The highest mean CPU of a minute, in thousandths of a core.
    var cpu_milli: UInt64
    # The highest working set of a minute, in bytes.
    var memory_bytes: UInt64
    # The mean CPU of the minutes measured, in thousandths of a core (rounded
    # down).
    var cpu_mean_milli: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_milli == other.cpu_milli
            and self.memory_bytes == other.memory_bytes
            and self.cpu_mean_milli == other.cpu_mean_milli
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Used { .. }` with its three fields."""
        writer.write(
            "Used { cpu_milli: ",
            self.cpu_milli,
            ", memory_bytes: ",
            self.memory_bytes,
            ", cpu_mean_milli: ",
            self.cpu_mean_milli,
            " }",
        )


@fieldwise_init
struct EndedRow(Copyable, Movable, Equatable, Writable):
    """The record of one ended allocation: the fields of the design's usage
    history (section 10.1). Times are milliseconds on the clock of the code that
    wrote the row (the registry's for a lease), ends since the Unix epoch."""

    # The allocation: until allocations have job ids, the lease id's text.
    var id: AllocationId
    # The profile key a run of the allocation named, if one did: the first a run
    # of it was queued with.
    var profile: Optional[ProfileKey]
    # The host it was booked on; empty for a request cancelled before it had one.
    var host: Optional[HostId]
    # What it booked; empty when it had no host.
    var booked: Optional[Booked]
    # How long it waited for its host: for a whole-node request, from when it was
    # first presented to the start of its lease; zero for an ordinary lease,
    # which is placed on arrival. Empty when it is not known.
    var queued_ms: Optional[UInt64]
    # From its start to its end: zero for a request cancelled before it had a
    # host; empty when the start is not known.
    var run_ms: Optional[UInt64]
    # Why it ended.
    var ended_reason: EndedReason
    # What became of the host set aside for a whole-node request.
    var drain_outcome: DrainOutcome
    # How many hosts a whole-node request gave up waiting for (drain give-ups);
    # empty for an ordinary lease, and when it is not known.
    var give_up_outcome: Optional[UInt32]
    # The end the estimate feed gave it, if the feed had one.
    var estimated_end: Optional[UInt64]
    # When it ended: the key's time.
    var actual_end: UInt64
    # `actual_end` less `estimated_end`, positive for an allocation that outlived
    # its estimate; empty without an estimate.
    var error_ms: Optional[Int64]
    # What it was measured to use; empty when nothing was measured.
    var used: Optional[Used]
    # What it used second by second over its run, as its host reported it, when
    # it did and the series is well formed; empty otherwise. Stored after `used`
    # and written only when present.
    var cpu_series: Optional[CpuSeries]
    # The name of the class the allocation's job was sized as, as the scheduler
    # names it; empty for an allocation of no job. Unlike `profile` it is any
    # text. Stored after the series and written only when present.
    var class_: Optional[String]
    # The attempt of the job the allocation booked for, when it is not the first;
    # empty for a first attempt and for an allocation of no job. Stored after the
    # class and written only when present.
    var attempt: Optional[UInt32]
    # The job's non-file memory second by second over its run, as its host
    # reported it, when it did and the series is well formed; empty otherwise.
    # Stored after the attempt and written only when present.
    var memory_series: Optional[MemorySeries]
    # When the attempt started, in milliseconds since the epoch, when it did;
    # empty otherwise. Stored after the memory series and written only when
    # present or when the row has a prediction or an outcome.
    var started_ms: Optional[UInt64]
    # What the placer predicted when it placed the allocation, when it recorded
    # one; empty otherwise, and when the stored bytes are not a prediction this
    # build reads. Stored after `started_ms` and written only when present or
    # when the row has an outcome (as a byte 0 then).
    var prediction: Optional[Prediction]
    # How the attempt the allocation booked for ended, as the job's record said
    # when the allocation was freed; empty when its writer could not tell and for
    # a row from before the field. Stored after the prediction and written only
    # when present.
    var end: Optional[JobOutcome]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and _opt_eq(self.profile, other.profile)
            and _opt_eq(self.host, other.host)
            and _opt_eq(self.booked, other.booked)
            and _opt_eq(self.queued_ms, other.queued_ms)
            and _opt_eq(self.run_ms, other.run_ms)
            and self.ended_reason == other.ended_reason
            and self.drain_outcome == other.drain_outcome
            and _opt_eq(self.give_up_outcome, other.give_up_outcome)
            and _opt_eq(self.estimated_end, other.estimated_end)
            and self.actual_end == other.actual_end
            and _opt_eq(self.error_ms, other.error_ms)
            and _opt_eq(self.used, other.used)
            and _opt_eq(self.cpu_series, other.cpu_series)
            and _opt_eq(self.class_, other.class_)
            and _opt_eq(self.attempt, other.attempt)
            and _opt_eq(self.memory_series, other.memory_series)
            and _opt_eq(self.started_ms, other.started_ms)
            and _opt_eq(self.prediction, other.prediction)
            and _opt_eq(self.end, other.end)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the allocation's id and end (a row's other fields are read
        through their own fields)."""
        writer.write(
            "EndedRow { id: ",
            self.id,
            ", actual_end: ",
            self.actual_end,
            " }",
        )


def ended_key(ended_at_ms: UInt64, id: AllocationId) -> String:
    """The key of the row of allocation `id`, which ended at `ended_at_ms`."""
    return ENDED_PREFIX + zero_padded(ended_at_ms, END_DIGITS) + "/" + id.as_str()


def ended_id_key(id: AllocationId) -> String:
    """The key of the index entry of allocation `id`."""
    return ENDED_ID_PREFIX + id.as_str()


trait AllocationLog(Movable, Deinitable):
    """Where the record of each ended allocation goes.

    `ended` is called on the thread that ended the allocation, after the caller's
    own lock is released, and must neither block nor fail: a log that cannot keep
    a row counts the loss itself."""

    def ended(self, row: EndedRow):
        """Takes the record of an allocation that ended."""
        ...


struct NoLog(AllocationLog, Copyable):
    """The log that keeps nothing."""

    def __init__(out self):
        """The log that keeps nothing."""
        pass

    def ended(self, row: EndedRow):
        """Keeps nothing."""
        pass


@fieldwise_init
struct EndedRead(Copyable, Movable, Equatable):
    """The rows `EndedHistory.range` read, and how many it skipped."""

    # The rows, oldest end first.
    var rows: List[EndedRow]
    # Rows in the range this build does not read (a later version, or bytes that
    # do not decode); they are left in place.
    var skipped: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.rows == other.rows and self.skipped == other.skipped

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Pruned(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What one call of `EndedHistory.prune_page` did."""

    # The rows it deleted, each with its index entry.
    var deleted: UInt64
    # Whether its page was full, so rows past the cutoff may be left for the next
    # call.
    var more: Bool

    def __eq__(self, other: Self) -> Bool:
        return self.deleted == other.deleted and self.more == other.more

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Pruned { deleted: .., more: .. }`."""
        writer.write(
            "Pruned { deleted: ", self.deleted, ", more: ", self.more, " }"
        )


@fieldwise_init
struct EndedKey(Copyable, Movable, Equatable, Writable):
    """Where a row is in the history: its end and its id, the two parts of its
    key. Keys compare as their rows sort: by end, then by id."""

    # When the allocation ended, in milliseconds since the Unix epoch.
    var ended_at_ms: UInt64
    # The allocation.
    var id: AllocationId

    @staticmethod
    def of(row: EndedRow) -> Self:
        """The key of `row`."""
        return Self(ended_at_ms=row.actual_end, id=row.id.copy())

    def text(self) -> String:
        """The key as text: the row's store key without its prefix,
        `<end, 20 digits>/<id>`."""
        return zero_padded(self.ended_at_ms, END_DIGITS) + "/" + self.id.as_str()

    @staticmethod
    def parse(text: String) -> Optional[EndedKey]:
        """The key whose text (`EndedKey.text`) is `text`, or empty for a text
        that no key has: no `/`, an end that is not 20 decimal digits or does not
        fit in a `UInt64`, or an id that is not an `AllocationId`."""
        var bytes = text.as_bytes()
        var slash = -1
        for i in range(len(bytes)):
            if bytes[i] == 0x2F:
                slash = i
                break
        if slash != END_DIGITS:
            return Optional[EndedKey]()
        var end = UInt64(0)
        for i in range(END_DIGITS):
            var b = bytes[i]
            if b < 0x30 or b > 0x39:
                return Optional[EndedKey]()
            var digit = UInt64(b - 0x30)
            if end > (UInt64.MAX - digit) // 10:
                return Optional[EndedKey]()
            end = end * 10 + digit
        try:
            var id = AllocationId.parse(String(text[byte = slash + 1 :]))
            return Optional[EndedKey](EndedKey(ended_at_ms=end, id=id^))
        except:
            return Optional[EndedKey]()

    def key(self) -> String:
        """The row's store key."""
        return ended_key(self.ended_at_ms, self.id)

    def __eq__(self, other: Self) -> Bool:
        return self.ended_at_ms == other.ended_at_ms and self.id == other.id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the key's text."""
        writer.write(self.text())


@fieldwise_init
struct EndedQuery(Copyable, Movable, Equatable):
    """What a page of the history is asked for."""

    # The last row of the previous page: the page starts after it. Empty: the
    # first page.
    var after: Optional[EndedKey]
    # Only rows that ended at or after this time, in milliseconds since the Unix
    # epoch.
    var from_ms: UInt64
    # Only rows that ended before this time, in milliseconds since the Unix
    # epoch. Empty: no upper bound.
    var before_ms: Optional[UInt64]
    # Only rows booked on this host. Empty: every host, and the rows with none.
    var host: Optional[HostId]
    # Only the row of this allocation. Empty: every allocation.
    var id: Optional[AllocationId]
    # The most rows the page holds (1 when below 1).
    var limit: Int

    def wants(self, row: EndedRow) -> Bool:
        """Whether `row` passes the host and allocation filters."""
        var host_ok = True
        if self.host:
            host_ok = Bool(row.host) and row.host.value() == self.host.value()
        var id_ok = True
        if self.id:
            id_ok = row.id == self.id.value()
        return host_ok and id_ok

    def __eq__(self, other: Self) -> Bool:
        return (
            _opt_eq(self.after, other.after)
            and self.from_ms == other.from_ms
            and _opt_eq(self.before_ms, other.before_ms)
            and _opt_eq(self.host, other.host)
            and _opt_eq(self.id, other.id)
            and self.limit == other.limit
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct EndedPage(Copyable, Movable, Equatable):
    """One page of the history."""

    # The rows, oldest end first (rows of one end in id order).
    var rows: List[EndedRow]
    # The cursor of the next page, the key of the last row here; empty when no
    # row that the query matches follows.
    var next: Optional[EndedKey]

    @staticmethod
    def empty() -> Self:
        """A page with no rows and no next page (Rust's `Default`)."""
        return Self(rows=List[EndedRow](), next=Optional[EndedKey]())

    def __eq__(self, other: Self) -> Bool:
        return self.rows == other.rows and _opt_eq(self.next, other.next)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
