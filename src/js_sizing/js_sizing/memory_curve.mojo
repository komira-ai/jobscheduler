# =============================================================================
# memory_curve.mojo: the memory curve of a class on the slot layout: what a job
# of the class would hold at each memory slot of its age (2 s slots to 128 s,
# then spans of 32 s: `memory_slot`), with the usual memory margin, and what a
# running job of the class is still projected to hold at each slot ahead
# (`MemoryCurve.ahead`); and the held-out window of its check 3.
#
# The port of `crates/js-sizing/src/memory_curve.rs`.
#
# The curve is read from a memory `Profile` (MiB, each slot the largest second)
# and the `TailSpans` kept beside it (each run's most in each span after
# 128 s), and is in bytes. The remaining maximum of a job of age `a`
# (`MemoryCurve.remaining_max`) is the 90th percentile, by run, of what the kept
# runs that reached `a` still held from `a` on, with the margin, never above
# the flat booking. All arithmetic is integer.
#
# What the port does differently from Rust:
#
#   - `MemoryCurve.of` and `from_first_run` take the profile and the spans as
#     two arguments (Rust takes them as a pair) and answer an `Optional`.
#   - `mean_charge` answers an `Optional[List[UInt64]]`.
#   - `HeldOut.write` and `read` are public (Mojo has no crate-private
#     visibility); `heap_bytes` counts one byte a run the window holds and not
#     the capacity of its list.
# =============================================================================

from ._arith import max64, min64, sat_add, sat_sub
from .curve import TAIL_SLOT, age_slot
from .profile_base import (
    CHECK_RUNS,
    MEMORY_UNIT,
    MIN_SLOT_RUNS,
    RunSeries,
    Weighted,
)
from .profile import (
    by_run_p90,
    slot_values,
    Profile,
)
from .record import RecordReader, RecordWriter
from .summary import sized
from .tail_spans import (
    HeldRun,
    MEMORY_SLOTS,
    TailSpans,
    held_by_slot,
    memory_slot,
    memory_slot_ms,
)
from .units import MIB


@fieldwise_init
struct _Covered(Copyable, ImplicitlyCopyable, Movable):
    """The first and the last memory slot of a job's age that a slot ahead
    covers."""

    var first: Int
    var last: Int


def _covered(age_ms: UInt64, k: Int) -> _Covered:
    """The memory slots of the age of a job `age_ms` old that memory slot `k`
    ahead covers: the first and the last."""
    var span = memory_slot_ms(k)
    var first = memory_slot(sat_add(age_ms, span.start))
    var last = MEMORY_SLOTS - 1
    if span.end:
        last = memory_slot(sat_sub(sat_add(age_ms, span.end.value()), 1))
    return _Covered(first, last)


def _rounded(num: UInt128, den: UInt128) -> UInt64:
    """`num / den` rounded to the nearest whole number, a half up, held to a
    `UInt64`; `den` is never 0 here."""
    var quotient = (num * 2 + den) // (den * 2)
    if quotient > UInt128(18446744073709551615):
        return 18446744073709551615
    return UInt64(quotient)


struct MemoryCurve(Copyable, Equatable, Movable):
    """What a class would hold at each slot of a job's age, and how many kept
    runs reached each slot."""

    var _booking: List[UInt64]
    var _reach: List[Int]
    var _top: List[UInt64]
    var _remaining: List[UInt64]
    var _flat_bytes: UInt64
    # Each kept run's decay weight and what it held at each memory slot it
    # reached (`memory_slot`; after 128 s, the most in each span): what
    # `ahead` reads.
    var _runs: List[HeldRun]
    # At each memory slot, the kept runs that reached it.
    var _slot_reach: List[Int]

    def __init__(
        out self,
        var booking: List[UInt64],
        var reach: List[Int],
        var top: List[UInt64],
        var remaining: List[UInt64],
        flat_bytes: UInt64,
        var runs: List[HeldRun],
        var slot_reach: List[Int],
    ):
        self._booking = booking^
        self._reach = reach^
        self._top = top^
        self._remaining = remaining^
        self._flat_bytes = flat_bytes
        self._runs = runs^
        self._slot_reach = slot_reach^

    @staticmethod
    def of(
        profile: Profile, spans: TailSpans, flat_bytes: UInt64, at_ms: UInt64
    ) -> Optional[Self]:
        """The memory curve of `profile` (with `spans`, the class's
        `TailSpans`) at `at_ms` for a class whose flat memory booking is
        `flat_bytes`, as the per-slot memory shadow reads it; None while the
        profile has scored fewer than `CHECK_RUNS` runs (the booking waits for
        none: `from_first_run`). Its booking at each slot is the charge of a
        job at age 0 there (`MemoryCurve.booking`). Its `top` holds, at a slot
        that at least one kept run reached, the largest value of those runs
        (unweighted) with the same margin and never above `flat_bytes`, and
        `flat_bytes` where none did. Its remaining maximum at each slot is the
        90th percentile by run of the kept runs' remaining peaks there
        (`MemoryCurve.remaining_max`)."""
        if profile.window().runs >= CHECK_RUNS:
            return Optional[Self](Self._read(profile, spans, flat_bytes, at_ms))
        return None

    @staticmethod
    def from_first_run(
        profile: Profile, spans: TailSpans, flat_bytes: UInt64, at_ms: UInt64
    ) -> Optional[Self]:
        """The memory curve of `profile` (with `spans`) at `at_ms` for a class
        whose flat memory booking is `flat_bytes`, from its first kept run, as
        the job service books it: read as `MemoryCurve.of` reads it, with no
        count of scored runs to wait for; None only for a profile that has
        kept no run. A slot one to nine kept runs of equal weight reached is
        charged the largest of what they still held with the margin
        (`MemoryCurve.remaining_max`), so one run is enough to charge a job."""
        if profile.runs() > 0:
            return Optional[Self](Self._read(profile, spans, flat_bytes, at_ms))
        return None

    @staticmethod
    def _margined(own: Optional[UInt32], flat_bytes: UInt64) -> UInt64:
        if own:
            return min64(sized(UInt64(own.value()) * MIB), flat_bytes)
        return flat_bytes

    @staticmethod
    def _read(
        profile: Profile, spans: TailSpans, flat_bytes: UInt64, at_ms: UInt64
    ) -> Self:
        """The curve of `profile` and `spans` at `at_ms` for a flat booking of
        `flat_bytes`, whatever its runs."""
        var remaining_p90 = profile.remaining_p90s(at_ms)
        var reach = List[Int]()
        var top = List[UInt64]()
        for slot in range(TAIL_SLOT):
            reach.append(profile.slot_runs(slot))
            top.append(Self._margined(profile.slot_max(slot), flat_bytes))
        reach.append(profile.tail_runs())
        top.append(Self._margined(profile.tail_max(), flat_bytes))
        var remaining = List[UInt64]()
        for i in range(len(remaining_p90.starts)):
            remaining.append(Self._margined(remaining_p90.starts[i], flat_bytes))
        remaining.append(Self._margined(remaining_p90.tail, flat_bytes))
        var runs = held_by_slot(profile, at_ms, spans)
        var slot_reach = List[Int]()
        for slot in range(MEMORY_SLOTS):
            var count = 0
            for i in range(len(runs)):
                if len(runs[i].held) > slot:
                    count += 1
            slot_reach.append(count)
        var curve = Self(
            List[UInt64](), reach^, top^, remaining^, flat_bytes, runs^, slot_reach^
        )
        curve._booking = curve.ahead(0)
        return curve^

    def booking(self, slot: Int) -> UInt64:
        """What a job of the class is charged at memory slot `slot` ahead when
        it is placed: the charge of a job at age 0 there (`MemoryCurve.ahead`
        at age 0), so a queued job is booked by the same row as the one it adds
        to its host once placed. It is the 90th percentile, by run, of what
        every kept run held at that age (after 128 s, the most each held in the
        span; nothing for a run that had ended by then), with the margin of the
        flat booking and never above it, at a slot one kept run reached as at
        one many did; 0 at a slot no kept run reached, or where nine in ten of
        them by weight had ended. A slot past the last (`MEMORY_SLOTS`) reads
        the last."""
        if slot > MEMORY_SLOTS - 1:
            return self._booking[MEMORY_SLOTS - 1]
        return self._booking[slot]

    def charge(self, age_ms: UInt64, k: Int) -> UInt64:
        """What a running job of this curve, `age_ms` old, is charged at memory
        slot `k` ahead (the milliseconds `memory_slot_ms` gives from now): the
        most, over the slots of the job's age that slot ahead covers, of the
        90th percentile by run of what the kept runs that reached the job's own
        age held at that age (nothing for a run that had ended by then), with
        the margin, never above the flat booking; the flat booking when no kept
        run reached the job's own age. A job partway into a slot of its age
        passes into the next within each slot ahead, so that slot charges it
        the larger of the two, and a peak that begins inside a slot ahead is
        never met uncharged."""
        var own = memory_slot(age_ms)
        if self._slot_reach[own] == 0:
            return self._flat_bytes
        var covered = _covered(age_ms, k)
        var best = UInt64(0)
        for slot in range(covered.first, covered.last + 1):
            best = max64(best, self._held_at(own, slot))
        return best

    def _held_at(self, own: Int, slot: Int) -> UInt64:
        """What a job whose own memory slot is `own` is charged at memory slot
        `slot` of its age: the 90th percentile by run of what the kept runs
        that reached `own` held at `slot`, a run that had ended by then
        counting as holding nothing, with the margin, never above the flat
        booking; 0 where the percentile is 0."""
        var at_slot = List[Weighted]()
        for i in range(len(self._runs)):
            if len(self._runs[i].held) > own:
                var value = UInt32(0)
                if len(self._runs[i].held) > slot:
                    value = self._runs[i].held[slot]
                at_slot.append(Weighted(value, self._runs[i].weight))
        var p90 = by_run_p90(at_slot^)
        if not p90 or p90.value() == 0:
            return 0
        return min64(sized(UInt64(p90.value()) * MIB), self._flat_bytes)

    def mean_charge(self, age_ms: UInt64, held: Optional[UInt64]) -> Optional[List[UInt64]]:
        """What a job of the class `age_ms` old (0: queued, or placed and not
        started) is charged at each of the `MEMORY_SLOTS` slots ahead by the
        mean charge (section 1 of the memory host charge design), in bytes,
        with no margin and never held to the flat booking: at slot `k`,
        `max(m(k), held x s(k))`.

        `m(k)`, the job's mean row: the mean, by run, of what the kept runs
        that reached the job's own memory slot held at the age the job will be
        there (after 128 s, the most each held in its span; 0 for a run that
        had ended by then). Each run counts at its decay weight, whatever time
        it covers in the slot. A slot ahead that covers several slots of the
        job's age takes the plain mean of the figures of those slots, not the
        largest. `s(k)`, the share, by the same weights, of those runs still
        running at the age the job will be at the start of slot `k`: 1 at slot
        0, and 0 once every one of them had ended. `held`, what the job
        reports holding now by a fresh report; None (no report, or a job not
        started) counts 0.

        A run that did not reach the job's own memory slot is not one of them.
        When every run that reached it is too old to weigh anything, each
        counts alike. None when no kept run reached the job's own memory slot:
        the job has outlived every kept run of its class. Each figure is
        rounded to the nearest byte."""
        var own = memory_slot(age_ms)
        var reached = List[Int]()
        var weighed = UInt128(0)
        for i in range(len(self._runs)):
            if len(self._runs[i].held) > own:
                reached.append(i)
                weighed += self._runs[i].weight
        if len(reached) == 0:
            return None
        var total = UInt128(0)
        for r in range(len(reached)):
            total += self._mean_weight(reached[r], weighed)
        var reported = UInt128(0)
        if held:
            reported = UInt128(held.value())
        var row = List[UInt64]()
        for k in range(MEMORY_SLOTS):
            var covered = _covered(age_ms, k)
            var sum = UInt128(0)
            var ages = UInt128(0)
            for slot in range(covered.first, covered.last + 1):
                for r in range(len(reached)):
                    var run = reached[r]
                    var mib = UInt32(0)
                    if len(self._runs[run].held) > slot:
                        mib = self._runs[run].held[slot]
                    sum += self._mean_weight(run, weighed) * UInt128(mib)
                ages += 1
            var mean = _rounded(sum * UInt128(MIB), total * ages)
            var start = memory_slot_ms(k).start
            var then = memory_slot(sat_add(age_ms, start))
            var running = UInt128(0)
            for r in range(len(reached)):
                if len(self._runs[reached[r]].held) > then:
                    running += self._mean_weight(reached[r], weighed)
            row.append(max64(mean, _rounded(reported * running, total)))
        return Optional[List[UInt64]](row^)

    def _mean_weight(self, run: Int, weighed: UInt128) -> UInt128:
        """A run's weight in the mean charge: runs too old to weigh anything
        still say what the class held, so they count alike."""
        if weighed == 0:
            return 1
        return self._runs[run].weight

    def reach(self, slot: Int) -> Int:
        """Kept runs that reached `slot` (for `TAIL_SLOT`, that lasted past
        128 s); a slot past it reads `TAIL_SLOT`."""
        if slot > TAIL_SLOT:
            return self._reach[TAIL_SLOT]
        return self._reach[slot]

    def _figure(self, slot: Int) -> UInt64:
        """The figure at `slot`: the booking (the 90th percentile by run of
        what every kept run held there, a run that had ended holding nothing,
        with the margin) where at least `MIN_SLOT_RUNS` kept runs reached it,
        the largest of those runs with the margin where one to three did, and
        the flat booking where none did."""
        if self._reach[slot] >= MIN_SLOT_RUNS:
            return self._booking[slot]
        return self._top[slot]

    def present(self, age_ms: UInt64) -> UInt64:
        """What a job `age_ms` old holds now, in bytes: the figure at its own
        slot (the booking, the 90th percentile by run over every kept run, a
        run that had ended holding nothing, so 0 where nine in ten by weight
        had ended, where at least `MIN_SLOT_RUNS` kept runs reached it, the
        largest of the one to three that did with the margin, never above
        flat), and the flat booking when none did (the job has outlived every
        kept run); never above its remaining maximum, so that what a job is
        charged is never below what it is taken to hold, and a reading above
        what the charges took the jobs to hold counts in full beside them."""
        return min64(self._figure(age_slot(age_ms)), self.remaining_max(age_ms))

    def remaining_max(self, age_ms: UInt64) -> UInt64:
        """The most a job `age_ms` old is charged as still to hold from now on,
        in bytes: the 90th percentile, by run (each its decay weight), of the
        remaining peaks of the kept runs that reached its own slot (a run's
        remaining peak is its largest value from that slot to its end; in the
        tail, its peak after 128 s), with the margin of the flat booking; the
        flat booking when no kept run reached its own slot. Never above the
        flat booking.

        It is the percentile, not the largest: in a class whose many runs hold
        little and few hold much, a young job is charged what most of its
        class's runs held, and as it outlives the small runs the runs that
        reached its age are the large ones, so its charge rises to theirs. With
        fewer than ten kept runs of equal weight at its slot it is the largest
        of them."""
        var own = age_slot(age_ms)
        if self._reach[own] == 0:
            return self._flat_bytes
        return self._remaining[own]

    def ahead(self, age_ms: UInt64) -> List[UInt64]:
        """What a running job `age_ms` old is charged as still to hold at each
        of the `MEMORY_SLOTS` slots ahead of it (`MemoryCurve.charge` at each),
        in bytes: at each slot, the 90th percentile, by run, of what the kept
        runs that reached the job's own age held at the age the job will be
        there (each its decay weight; from 128 s on, the most each held in its
        span of 32 s; nothing for a run that had ended by then), with the
        margin of the flat booking and never above it; 0 where nine in ten of
        them by weight had ended. One whose own age no kept run reached is
        charged the flat booking at every slot. Its row at age 0 is the class's
        booking (`MemoryCurve.booking`)."""
        # The row at age 0 is read once, as the booking; every queued job is
        # charged it.
        if age_ms == 0 and len(self._booking) == MEMORY_SLOTS:
            return self._booking.copy()
        var own = memory_slot(age_ms)
        var out = List[UInt64]()
        if self._slot_reach[own] == 0:
            for _ in range(MEMORY_SLOTS):
                out.append(self._flat_bytes)
            return out^
        var figures = List[UInt64]()
        for slot in range(MEMORY_SLOTS):
            if slot < own:
                figures.append(0)
            else:
                figures.append(self._held_at(own, slot))
        for k in range(MEMORY_SLOTS):
            var covered = _covered(age_ms, k)
            var best = UInt64(0)
            for i in range(covered.first, covered.last + 1):
                best = max64(best, figures[i])
            out.append(best)
        return out^

    def mean_charge_at(self, age_ms: UInt64, held: UInt64, k: Int) -> Optional[UInt64]:
        """What the mean charge (section 1 of the memory host charge design)
        charges a running job of this curve, `age_ms` old and holding `held`
        bytes by a fresh report (0 with none), at memory slot `k` ahead
        (`memory_slot_ms`): `max(m(k), held * s(k))`, in bytes, rounded down;
        None when no kept run reached the job's own age (the job has outlived
        every kept run of its class).

        The population is the kept runs that reached the job's own age. `m(k)`
        is their mean, each run at its decay weight, of what each held at the
        ages slot `k` covers, a run that had ended by an age counting 0 there;
        a slot that covers several ages takes the mean of those ages, not the
        largest. `s(k)` is the share of the population, by the same weights,
        still running at those ages, so a job's report is carried ahead only
        as far as its class's runs ran. No margin is added and the flat
        booking caps nothing. When every run of the population is too old to
        weigh, each counts as one."""
        var own = memory_slot(age_ms)
        var population = List[Int]()
        var weighs = False
        for i in range(len(self._runs)):
            if len(self._runs[i].held) > own:
                population.append(i)
                if self._runs[i].weight > 0:
                    weighs = True
        if len(population) == 0:
            return None
        var covered = _covered(age_ms, k)
        var sum = UInt128(0)
        var running = UInt128(0)
        var total = UInt128(0)
        for p in range(len(population)):
            var run = population[p]
            var weight = UInt128(1)
            if weighs:
                weight = self._runs[run].weight
            for slot in range(covered.first, covered.last + 1):
                total += weight
                if len(self._runs[run].held) > slot:
                    sum += weight * UInt128(self._runs[run].held[slot]) * UInt128(MIB)
                    running += weight
        var mean = sum // total
        var carried = UInt128(held) * running // total
        var best = mean
        if carried > best:
            best = carried
        if best > UInt128(18446744073709551615):
            return Optional[UInt64](18446744073709551615)
        return Optional[UInt64](UInt64(best))

    def age0(self) -> UInt64:
        """The remaining maximum of a job just started."""
        return self.remaining_max(0)

    def misses(self, run: RunSeries) -> Bool:
        """Whether `run`, a finished run of the class, held more at some age
        than this curve (the class's curve before it learned the run) had
        charged it from there on. Its slots are walked in age order (its start
        slots, then `TAIL_SLOT` with its peak after 128 s when it lasted past
        it); the charge is the smallest remaining maximum
        (`MemoryCurve.remaining_max`) over the slots walked so far, where a
        slot no kept run reached leaves the charge as it was (the run outlived
        every kept run, and only memory that then rose above what it was
        charged counts). The run misses when its value, in bytes, is above the
        charge at some slot. A series with no point never misses."""
        var values = slot_values(MEMORY_UNIT, run)
        if not values:
            return False
        var charge = self._flat_bytes
        var slots = values.value().slots.copy()
        for slot in range(len(slots)):
            if self._reach[slot] > 0:
                charge = min64(charge, self._remaining[slot])
            if UInt64(slots[slot]) * MIB > charge:
                return True
        var tail = values.value().tail
        if tail:
            if self._reach[TAIL_SLOT] > 0:
                charge = min64(charge, self._remaining[TAIL_SLOT])
            if UInt64(tail.value()) * MIB > charge:
                return True
        return False

    def __eq__(self, other: Self) -> Bool:
        if (
            self._flat_bytes != other._flat_bytes
            or len(self._booking) != len(other._booking)
            or len(self._reach) != len(other._reach)
            or len(self._top) != len(other._top)
            or len(self._remaining) != len(other._remaining)
            or len(self._runs) != len(other._runs)
            or len(self._slot_reach) != len(other._slot_reach)
        ):
            return False
        for i in range(len(self._booking)):
            if self._booking[i] != other._booking[i]:
                return False
        for i in range(len(self._reach)):
            if self._reach[i] != other._reach[i]:
                return False
        for i in range(len(self._top)):
            if self._top[i] != other._top[i]:
                return False
        for i in range(len(self._remaining)):
            if self._remaining[i] != other._remaining[i]:
                return False
        for i in range(len(self._slot_reach)):
            if self._slot_reach[i] != other._slot_reach[i]:
                return False
        for i in range(len(self._runs)):
            if self._runs[i].weight != other._runs[i].weight:
                return False
            if len(self._runs[i].held) != len(other._runs[i].held):
                return False
            for s in range(len(self._runs[i].held)):
                if self._runs[i].held[s] != other._runs[i].held[s]:
                    return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct HeldOut(Copyable, Equatable, Movable):
    """Check 3's window of a class's memory: whether each of its last
    `CHECK_RUNS` scored runs held more memory than its class charged it before
    it. While its window holds a miss the per-slot memory shadow reads no curve
    for the class. The caller judges each run: one its class booked flat that
    ran to its end passes, and one its host's memory ended misses when it held
    more than its charge up to the end."""

    var missed: List[Bool]
    """Each scored run's flag, oldest first."""

    def __init__(out self):
        """An empty window."""
        self.missed = List[Bool]()

    def write(self, mut out: RecordWriter):
        """Writes the window's stored form (`StoredClass`): each scored run's
        flag, oldest first."""
        out.list_len(len(self.missed))
        for i in range(len(self.missed)):
            out.flag(self.missed[i])

    @staticmethod
    def read(mut input: RecordReader) -> Optional[Self]:
        """Reads a window `HeldOut.write` wrote: at most `CHECK_RUNS` scored
        runs; None when the reader could not."""
        var out = Self()
        var count = input.list_len(CHECK_RUNS)
        for _ in range(count):
            out.missed.append(input.flag())
        if not input.ok():
            return None
        return Optional[Self](out^)

    def push(mut self, missed: Bool):
        """Records one scored run, `missed` when it held more than its charge;
        the window keeps the last `CHECK_RUNS`."""
        if len(self.missed) == CHECK_RUNS:
            _ = self.missed.pop(0)
        self.missed.append(missed)

    def heap_bytes(self) -> Int:
        """The bytes the window holds outside itself: one a run, which never
        grows past `CHECK_RUNS` runs."""
        return len(self.missed)

    def misses(self) -> Int:
        """Runs in the window that held more than their charge."""
        var count = 0
        for i in range(len(self.missed)):
            if self.missed[i]:
                count += 1
        return count

    def pass_all(self) -> Bool:
        """Whether the check holds: no run in the window held more than its
        charge. A memory overrun is a kill risk, so no miss is allowed. Rust's
        `pass`."""
        return self.misses() == 0

    def __eq__(self, other: Self) -> Bool:
        if len(self.missed) != len(other.missed):
            return False
        for i in range(len(self.missed)):
            if self.missed[i] != other.missed[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other
