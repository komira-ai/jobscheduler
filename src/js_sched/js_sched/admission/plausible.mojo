# =============================================================================
# admission/plausible.mojo: whether a worker's CPU signal can be believed: the
# plausibility check of the placement-by-load design (section "Lying or stuck
# node, restart").
#
# The port of crates/js-sched/src/admission/plausible.rs.
#
# A lease's CPU time arrives only with its result, so a long lease would land
# hours of CPU in one short span. The check therefore counts only the leases
# that were admitted and ended inside a span of readings, and compares their
# summed CPU time with the growth of the node's CPU counter over the same
# span. The counter holds every other process of the host too, so on a healthy
# node its growth can only exceed that sum. The span is the newest window,
# extended back one window at a time until the leases in it used
# `SPAN_CPU_USEC` (60 core-seconds), and never longer than `SPAN_MAX_USEC` (an
# hour of the agent's clock). A span that never holds that much leaves the
# window *unchecked*, not failed, and the time unchecked is counted. Growth
# below half the sum marks the signal implausible, and the worker is charged
# by prediction until a later comparison agrees.
#
# A worker that held no lease through a window and whose counter says it was
# busy on more than half its cores, for `IDLE_HIGH_WINDOWS` such windows in a
# row, is marked the same way, until a window with no lease reads half its
# cores or less.
#
# Everything here is plain arithmetic on values the ledger hands in; time is
# the scheduler's `FarmTime` (when a lease was admitted, when it ended, when a
# reading arrived) and the agent's monotonic clock (how long a span is), never
# a clock read.
#
# Departures from the Rust: the crate-private items (`SPAN_CPU_USEC`,
# `SPAN_MAX_USEC`, `IDLE_HIGH_WINDOWS`, `Mark`, `Check`) are public, since
# Mojo has no crate privacy. The idle run stops counting at
# `IDLE_HIGH_WINDOWS` instead of at the top of u32 (nothing reads it past
# that). The queue of marks is a `List` rebuilt when its
# front is let go, and the map of awaited leases is a `List` of entries
# searched linearly (its order is never observable). The tuple argument of
# `window` is two arguments. The sort of the runs is a stable insertion sort.
# =============================================================================

from js_types.sched import FarmTime, LeaseId

from .counters import LoadCounters

# The lease CPU time a span must hold before the check compares it with the
# counter: 60 core-seconds, in microseconds.
comptime SPAN_CPU_USEC: UInt64 = 60_000_000

# The longest span, in microseconds of the agent's clock: one hour.
comptime SPAN_MAX_USEC: UInt64 = 3_600_000_000

# Windows in a row in which a worker with no lease reports more than half its
# cores before its signal is marked implausible.
comptime IDLE_HIGH_WINDOWS: UInt32 = 3

# The verdicts of the comparison of one window.
# The counter grew by at least half the leases' CPU time.
comptime _AGREES: UInt8 = 0
# It grew by less.
comptime _DISAGREES: UInt8 = 1
# No span of at most an hour held enough lease CPU time to compare.
comptime _UNCHECKED: UInt8 = 2


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    # Rust `saturating_add` on u64.
    if b <= UInt64.MAX - a:
        return a + b
    return UInt64.MAX


def _sat_sub(a: UInt64, b: UInt64) -> UInt64:
    # Rust `saturating_sub` on u64.
    if a >= b:
        return a - b
    return 0


def _sat_double(a: UInt64) -> UInt64:
    # Rust `saturating_mul(2)` on u64.
    return _sat_add(a, a)


@fieldwise_init
struct Mark(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """An accepted reading, as the check keeps it."""

    # When the reading arrived, on the scheduler's clock.
    var arrived: FarmTime
    # The agent's clock when it took the reading.
    var mono_usec: UInt64
    # The node's cumulative CPU counter.
    var cpu_usec: UInt64

    @staticmethod
    def new(arrived: FarmTime, mono_usec: UInt64, cpu_usec: UInt64) -> Self:
        """A reading that arrived at `arrived`, taken at `mono_usec` on the
        agent's clock with the counter at `cpu_usec`."""
        return Self(arrived, mono_usec, cpu_usec)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.arrived == other.arrived
            and self.mono_usec == other.mono_usec
            and self.cpu_usec == other.cpu_usec
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct _Run(ImplicitlyCopyable, Copyable, Movable):
    """A lease that ended, with the CPU time its result reported."""

    var admitted: FarmTime
    # When it left the ledger, or when its CPU time arrived if that was later:
    # by then the run had used all of it.
    var ended: FarmTime
    var cpu_usec: UInt64


@fieldwise_init
struct _Awaiting(ImplicitlyCopyable, Copyable, Movable):
    """A lease that left the ledger before its CPU time arrived."""

    var lease: LeaseId
    var admitted: FarmTime


struct Check(Copyable, Movable):
    """The check's state for one worker."""

    # The accepted readings of the worker's current session, oldest first,
    # back at most `SPAN_MAX_USEC` from the newest.
    var _marks: List[Mark]
    # The leases admitted after the oldest mark that ended with their CPU time
    # known.
    var _runs: List[_Run]
    # The leases admitted after the oldest mark that ended with their CPU time
    # unknown, one entry per lease.
    var _awaiting: List[_Awaiting]
    # Some lease was on the ledger at some moment since the newest mark.
    var _lease_in_window: Bool
    # Windows in a row with no lease that read more than half the worker's
    # cores.
    var _idle_high: UInt32
    # The comparison of lease CPU with the counter found the signal
    # implausible and no later comparison agreed.
    var _lease_cpu_implausible: Bool
    # The idle rule marked the signal and no later idle window read half the
    # cores or less.
    var _idle_implausible: Bool
    # The agent-clock time of the windows in a row, up to the newest, that
    # were unchecked.
    var _unchecked_usec: UInt64

    def __init__(out self):
        self._marks = List[Mark]()
        self._runs = List[_Run]()
        self._awaiting = List[_Awaiting]()
        self._lease_in_window = False
        self._idle_high = 0
        self._lease_cpu_implausible = False
        self._idle_implausible = False
        self._unchecked_usec = 0

    def implausible(self) -> Bool:
        """Whether the signal is marked implausible, by either rule."""
        return self._lease_cpu_implausible or self._idle_implausible

    def lease_cpu_implausible(self) -> Bool:
        """Whether the comparison of lease CPU with the counter marked the
        signal."""
        return self._lease_cpu_implausible

    def idle_implausible(self) -> Bool:
        """Whether the idle rule marked the signal."""
        return self._idle_implausible

    def unchecked_usec(self) -> UInt64:
        """The agent-clock time of the windows in a row, up to the newest,
        that were unchecked."""
        return self._unchecked_usec

    def lease_present(mut self):
        """A lease was put on the ledger: the window under way is not idle."""
        self._lease_in_window = True

    def ended(
        mut self,
        lease: LeaseId,
        admitted: Optional[FarmTime],
        cpu_usec: Optional[UInt64],
        now: FarmTime,
    ):
        """`lease` left the ledger at `now`. Only an action lease admitted by
        placement (not one recovered, whose start is not known) can be
        counted: `admitted` is empty for the others, and they are not kept;
        nor is any lease while the worker has no accepted reading (a worker
        that sends none would otherwise keep every lease for good). `cpu_usec`
        is its CPU time if it arrived already."""
        # With no mark yet, no span can hold the lease: its run began before
        # any reading.
        if len(self._marks) == 0 or not admitted:
            return
        var start = admitted.value()
        if cpu_usec:
            self._runs.append(_Run(start, now, cpu_usec.value()))
        else:
            # A second entry for the lease replaces the first, as a map does.
            for i in range(len(self._awaiting)):
                if self._awaiting[i].lease == lease:
                    self._awaiting[i] = _Awaiting(lease, start)
                    return
            self._awaiting.append(_Awaiting(lease, start))

    def late_cpu(
        mut self, lease: LeaseId, cpu_usec: UInt64, now: FarmTime
    ) -> Bool:
        """The CPU time of `lease`, which left the ledger before it arrived,
        arrived at `now`. Answers whether the check was waiting for it."""
        for i in range(len(self._awaiting)):
            if self._awaiting[i].lease == lease:
                var admitted = self._awaiting[i].admitted
                _ = self._awaiting.pop(i)
                self._runs.append(_Run(admitted, now, cpu_usec))
                return True
        return False

    def new_session(mut self):
        """A new session: its counter says nothing about the old one's, so
        the spans start again. A signal marked implausible stays marked until
        a comparison or an idle window of the new session clears it: a
        restarted agent is believed no sooner than a running one, and the
        unchecked time runs on."""
        self._marks.clear()
        self._runs.clear()
        self._awaiting.clear()
        self._idle_high = 0

    def baseline(mut self, mark: Mark, leases: Bool):
        """The first accepted reading of a session, which gives no window.
        `leases` is whether the ledger holds a lease now."""
        self._marks.append(mark)
        self._lease_in_window = leases

    def window(
        mut self,
        mark: Mark,
        busy_millis: UInt32,
        cpu_capacity: UInt64,
        leases: Bool,
        mut counters: LoadCounters,
    ):
        """An accepted reading that closes a window: `busy_millis` is the
        cores the counter says were busy over it, `cpu_capacity` the worker's
        cores, both in millicores, and `leases` whether the ledger holds a
        lease now. Applies the idle rule and the comparison, and counts what
        they found in `counters`."""
        var idle = not self._lease_in_window
        self._lease_in_window = leases
        self._idle_rule(idle, UInt64(busy_millis), cpu_capacity, counters)
        var before = mark.mono_usec
        if len(self._marks) > 0:
            before = self._marks[len(self._marks) - 1].mono_usec
        self._marks.append(mark)
        self._prune(mark)
        var verdict = self._compare(mark)
        if verdict == _AGREES:
            counters.signal_checked_windows += 1
            self._lease_cpu_implausible = False
            self._unchecked_usec = 0
        elif verdict == _DISAGREES:
            counters.signal_checked_windows += 1
            if not self._lease_cpu_implausible:
                counters.signal_implausible_lease_cpu += 1
            self._lease_cpu_implausible = True
            self._unchecked_usec = 0
        else:
            var length = _sat_sub(mark.mono_usec, before)
            counters.signal_unchecked_windows += 1
            counters.signal_unchecked_usec = _sat_add(
                counters.signal_unchecked_usec, length
            )
            self._unchecked_usec = _sat_add(self._unchecked_usec, length)

    def _idle_rule(
        mut self,
        idle: Bool,
        busy: UInt64,
        capacity: UInt64,
        mut counters: LoadCounters,
    ):
        # A worker with no lease all window that reads more than half its
        # cores, for `IDLE_HIGH_WINDOWS` windows in a row, is marked; an idle
        # window at half or below clears the mark. A window with a lease says
        # nothing either way and ends the run.
        if not idle:
            self._idle_high = 0
            return
        if capacity > 0 and _sat_double(busy) > capacity:
            # The run only matters up to `IDLE_HIGH_WINDOWS`, so it stops
            # counting there (Rust counts to the top of u32: the same answers).
            if self._idle_high < IDLE_HIGH_WINDOWS:
                self._idle_high += 1
            if (
                self._idle_high >= IDLE_HIGH_WINDOWS
                and not self._idle_implausible
            ):
                self._idle_implausible = True
                counters.signal_implausible_idle += 1
        else:
            self._idle_high = 0
            self._idle_implausible = False

    def _prune(mut self, newest: Mark):
        # Lets go of the marks older than the longest span from `newest`, the
        # newest mark, and of the leases no span from the oldest mark left can
        # hold (admitted at or before it).
        var first = 0
        while first < len(self._marks) and (
            _sat_sub(newest.mono_usec, self._marks[first].mono_usec)
            > SPAN_MAX_USEC
        ):
            first += 1
        if first > 0:
            var kept = List[Mark]()
            for i in range(first, len(self._marks)):
                kept.append(self._marks[i])
            self._marks = kept^
        # The newest mark is never let go (its span is zero), so a mark is
        # always left.
        var oldest = self._marks[0].arrived
        var runs = List[_Run]()
        for i in range(len(self._runs)):
            if self._runs[i].admitted > oldest:
                runs.append(self._runs[i])
        self._runs = runs^
        var awaiting = List[_Awaiting]()
        for i in range(len(self._awaiting)):
            if self._awaiting[i].admitted > oldest:
                awaiting.append(self._awaiting[i])
        self._awaiting = awaiting^

    def _compare(self, newest: Mark) -> UInt8:
        # Compares the CPU time of the leases admitted after an earlier mark
        # and ended before `newest` (the last of the marks) arrived with the
        # counter's growth since that earlier mark, taking the nearest earlier
        # mark whose span holds `SPAN_CPU_USEC`.
        #
        # A lease admitted at the very time a reading arrived, or ended at the
        # very time the newest did, is left out of that span: the order of the
        # two inside one moment is not known, so some of its CPU may lie
        # outside the span.
        var runs = List[_Run]()
        for i in range(len(self._runs)):
            var run = self._runs[i]
            if run.ended < newest.arrived:
                # Stable insertion, latest admission first.
                var at = len(runs)
                while at > 0 and runs[at - 1].admitted < run.admitted:
                    at -= 1
                runs.insert(at, run)
        var next = 0
        var sum: UInt64 = 0
        var m = len(self._marks) - 1
        while m > 0:
            m -= 1
            var start = self._marks[m]
            while next < len(runs) and runs[next].admitted > start.arrived:
                sum = _sat_add(sum, runs[next].cpu_usec)
                next += 1
            if sum >= SPAN_CPU_USEC:
                var growth = _sat_sub(newest.cpu_usec, start.cpu_usec)
                if _sat_double(growth) < sum:
                    return _DISAGREES
                return _AGREES
        return _UNCHECKED
