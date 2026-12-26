# =============================================================================
# curve.mojo: the CPU curve of a class on the slot layout: what a job of the
# class books at each 2 s slot of its age, the four checks that measure how
# well it fits, and what a running job of the class is still charged at each
# slot ahead.
#
# The port of `crates/js-sizing/src/curve.rs`.
#
# A class books its curve from its first kept run: each slot from the runs that
# reached it. More runs only refine it; nothing turns it flat for want of runs,
# and nothing widens it. The curve is read from a `Profile` in sixteenths of a
# core and booked in millicores. All arithmetic is integer.
#
# What the port does differently from Rust:
#
#   - `Checks.pass` is `Checks.pass_all`, because `pass` is a keyword.
#   - `SeriesWindow.write` and `read` are public (Mojo has no crate-private
#     visibility); `heap_bytes` counts one byte a flag the window holds and not
#     the capacity of its list.
# =============================================================================

from ._arith import div_ceil, max64, min64
from .profile_base import (
    CHECK_RUNS,
    START_SLOTS,
)
from .profile import (
    Profile,
)
from .record import RecordReader, RecordWriter

# The slots of a curve: the start slots of 2 s, then the slot from 128 s on.
comptime CURVE_SLOTS: Int = START_SLOTS + 1
# The slot from 128 s of age on.
comptime TAIL_SLOT: Int = START_SLOTS
# Check 3: at most this many of the last 16 scored runs overran their predicted
# peak.
comptime MAX_OVERRUNS: Int = 3
# Check 4: at least this many of the last 16 runs carried a usable CPU series.
comptime MIN_USABLE_SERIES: Int = 12

# Milliseconds of one slot.
comptime _SLOT_MS: UInt64 = 2000


def age_slot(age_ms: UInt64) -> Int:
    """The slot a job `age_ms` old is in: its age over 2 s, and `TAIL_SLOT` from
    128 s on."""
    var slot = age_ms // _SLOT_MS
    if slot > UInt64(TAIL_SLOT):
        return TAIL_SLOT
    return Int(slot)


struct SeriesWindow(Copyable, Equatable, Movable):
    """Whether each of a class's last `CHECK_RUNS` runs carried a usable CPU
    series (one that was learned or that the profile chose not to learn, as
    opposed to one that was missing or disagreed with the run's CPU time). It
    is check 4's window."""

    var runs_seen: List[Bool]
    """Each run's flag, oldest first."""

    def __init__(out self):
        """An empty window."""
        self.runs_seen = List[Bool]()

    def write(self, mut out: RecordWriter):
        """Writes the window's stored form (`StoredClass`): each run's flag,
        oldest first."""
        out.list_len(len(self.runs_seen))
        for i in range(len(self.runs_seen)):
            out.flag(self.runs_seen[i])

    @staticmethod
    def read(mut input: RecordReader) -> Optional[Self]:
        """Reads a window `SeriesWindow.write` wrote: at most `CHECK_RUNS`
        runs; None when the reader could not."""
        var out = Self()
        var count = input.list_len(CHECK_RUNS)
        for _ in range(count):
            out.runs_seen.append(input.flag())
        if not input.ok():
            return None
        return Optional[Self](out^)

    def push(mut self, usable: Bool):
        """Records one run; the window keeps the last `CHECK_RUNS`."""
        if len(self.runs_seen) == CHECK_RUNS:
            _ = self.runs_seen.pop(0)
        self.runs_seen.append(usable)

    def heap_bytes(self) -> Int:
        """The bytes the window holds outside itself: one a run, which never
        grows past `CHECK_RUNS` runs."""
        return len(self.runs_seen)

    def usable(self) -> Int:
        """Runs in the window whose series was usable."""
        var count = 0
        for i in range(len(self.runs_seen)):
            if self.runs_seen[i]:
                count += 1
        return count

    def runs(self) -> Int:
        """Runs in the window."""
        return len(self.runs_seen)

    def __eq__(self, other: Self) -> Bool:
        if len(self.runs_seen) != len(other.runs_seen):
            return False
        for i in range(len(self.runs_seen)):
            if self.runs_seen[i] != other.runs_seen[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Checks(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The four checks of a class's curve, measured at each pass and gating
    nothing: a class books its curve whatever they say."""

    var scored: Bool
    """Check 1: the profile scored `CHECK_RUNS` runs."""
    var shaped: Bool
    """Check 2: the profile's own shape rule holds (the curve's error is at
    most `FIT_PERMILLE` per mille of flat's)."""
    var calibrated: Bool
    """Check 3: at most `MAX_OVERRUNS` of the scored runs overran their
    predicted peak."""
    var usable: Bool
    """Check 4: at least `MIN_USABLE_SERIES` of the last runs carried a usable
    series."""

    @staticmethod
    def of(profile: Profile, series: SeriesWindow) -> Self:
        """The four checks of `profile` and its `series` window."""
        return Self(
            profile.window().runs == CHECK_RUNS,
            profile.shaped(),
            profile.overruns() <= MAX_OVERRUNS,
            series.usable() >= MIN_USABLE_SERIES,
        )

    def pass_all(self) -> Bool:
        """Whether all four hold (what the checks gated before they became
        measurements; still counted on `/metrics`). Rust's `pass`."""
        return self.scored and self.shaped and self.calibrated and self.usable

    def __eq__(self, other: Self) -> Bool:
        return (
            self.scored == other.scored
            and self.shaped == other.shaped
            and self.calibrated == other.calibrated
            and self.usable == other.usable
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Clamp(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The bounds every slot of a curve is held to, in millicores."""

    var least_millis: UInt64
    """The least a slot books."""
    var most_millis: UInt64
    """The most a slot books (a share of the host)."""

    def hold(self, x: UInt64) -> UInt64:
        """`min(max(x, least), most)`."""
        return min64(max64(x, self.least_millis), self.most_millis)

    def __eq__(self, other: Self) -> Bool:
        return self.least_millis == other.least_millis and self.most_millis == other.most_millis

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _millicores(sixteenths: UInt32) -> UInt64:
    """Sixteenths of a core as millicores, rounded up: a booking never rounds
    below the use."""
    return div_ceil(UInt64(sixteenths) * 1000, 16)


struct Curve(Copyable, Equatable, Movable):
    """What a class books at each slot of a job's age, and how many kept runs
    reached each slot."""

    var _booking: List[UInt64]
    var _reach: List[Int]

    def __init__(out self, var booking: List[UInt64], var reach: List[Int]):
        self._booking = booking^
        self._reach = reach^

    @staticmethod
    def of(profile: Profile, flat_millis: UInt64, clamp: Clamp, at_ms: UInt64) -> Self:
        """The curve of `profile` at `at_ms`. A start slot books the decayed
        mean of the kept runs that reached it (`Profile.slot_mean`), held to
        `clamp`, from the first such run; one no run reached (or whose runs
        are all too old to weigh) books `flat_millis` held to `clamp`.
        `TAIL_SLOT` books the mean past 128 s, held to `clamp`, from the first
        run that lasted past 128 s, else `flat_millis` so held. The mean, not
        the 90th percentile: booked for every class, a slot's 90th percentile
        sits near the class's burst wherever its runs' bursts land and books
        about three times what they use. A class with no kept run books
        `flat_millis` at every slot."""
        var flat = clamp.hold(flat_millis)
        var means = profile.slot_means(at_ms)
        var booking = List[UInt64]()
        var reach = List[Int]()
        for s in range(len(means)):
            if means[s]:
                booking.append(clamp.hold(_millicores(means[s].value())))
            else:
                booking.append(flat)
            reach.append(profile.slot_runs(s))
        var tail = profile.tail(at_ms)
        if tail:
            booking.append(clamp.hold(_millicores(tail.value())))
        else:
            booking.append(flat)
        reach.append(profile.tail_runs())
        return Self(booking^, reach^)

    @staticmethod
    def level(profile: Profile, flat_millis: UInt64) -> Self:
        """The curve of a class that books one flat number, `flat_millis` at
        every slot, with the reach of `profile`'s slots: a running job of the
        class is then charged its flat number at each slot ahead some run of
        the class reached, and nothing from the slot every run had ended by
        (`Curve.charge`), where a flat charge held it at every slot for as
        long as it ran. A job booked flat still books `flat_millis` at every
        slot when it is placed."""
        var booking = List[UInt64]()
        var reach = List[Int]()
        for s in range(START_SLOTS):
            reach.append(profile.slot_runs(s))
        reach.append(profile.tail_runs())
        for _ in range(CURVE_SLOTS):
            booking.append(flat_millis)
        return Self(booking^, reach^)

    def booking(self, slot: Int) -> UInt64:
        """What a job books at `slot`; a slot past `TAIL_SLOT` reads
        `TAIL_SLOT`."""
        if slot > TAIL_SLOT:
            return self._booking[TAIL_SLOT]
        return self._booking[slot]

    def reach(self, slot: Int) -> Int:
        """Kept runs that reached `slot` (for `TAIL_SLOT`, that lasted past
        128 s); a slot past it reads `TAIL_SLOT`."""
        if slot > TAIL_SLOT:
            return self._reach[TAIL_SLOT]
        return self._reach[slot]

    def peak(self) -> UInt64:
        """The largest booking over all slots."""
        var best = UInt64(0)
        for i in range(len(self._booking)):
            best = max64(best, self._booking[i])
        return best

    def charge(self, age_ms: UInt64, k: Int, flat_millis: UInt64) -> UInt64:
        """What a running job of this curve, `age_ms` old, is charged `k` slots
        ahead (`k == TAIL_SLOT` and more mean from 128 s on). A job in the tail
        books the tail. A job whose own slot no kept run reached has outlived
        the recorded runs and books `flat_millis` throughout. Otherwise it is
        charged the booking of the slot it will be in, the mean of the runs
        still running there: a job charged at that slot is one still running,
        so a run that had ended is not counted as using nothing. A slot no run
        reached charges 0: every run had ended by then, and so will the job."""
        var i = age_slot(age_ms)
        if i == TAIL_SLOT:
            return self.booking(TAIL_SLOT)
        var own = self.reach(i)
        if own == 0:
            return flat_millis
        var slot = TAIL_SLOT
        if k < TAIL_SLOT - i:
            slot = i + k
        if self.reach(slot) == 0:
            return 0
        return self.booking(slot)

    def __eq__(self, other: Self) -> Bool:
        if len(self._booking) != len(other._booking) or len(self._reach) != len(other._reach):
            return False
        for i in range(len(self._booking)):
            if self._booking[i] != other._booking[i]:
                return False
        for i in range(len(self._reach)):
            if self._reach[i] != other._reach[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other
