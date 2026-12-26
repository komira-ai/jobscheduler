# =============================================================================
# tail_spans.mojo: what a memory class's kept runs held after their 128th
# second, span by span, and the slots a memory curve of the slot layout is
# judged at (`MemoryCurve`).
#
# The port of `crates/js-sizing/src/tail_spans.rs`, and of
# `Profile::held_by_slot` of `profile.rs` (here the free function
# `held_by_slot`, because `Profile` is defined before `TailSpans` and Mojo
# modules do not import each other in a circle).
#
# A memory profile keeps each run's start slots and only its peak after 128 s,
# so a curve read from it alone charges a job of 128 s or more the class's peak
# after 128 s at every age ahead. `TailSpans` keeps beside it, for each kept
# memory run, the most it held in each span of `TAIL_SPAN_SECS` of its age from
# 128 s on (`TAIL_SPANS` of them, the last holding the most from its start to
# the run's end). A run the spans do not hold is taken to hold its peak after
# 128 s in each span it reached, which is what a curve without spans charges.
#
# A slot curve is judged at `MEMORY_SLOTS` slots ahead: the 64 slots of 2 s of
# the first 128 s, then one of `TAIL_SPAN_SECS` for each tail span, the last
# from `memory_slot_ms`'s start on. A job's age falls in the slot `memory_slot`
# names by the same layout.
#
# What the port does differently from Rust:
#
#   - `memory_slot_ms` answers a `SlotSpan` (start and an optional end).
#   - `TailSpans.runs` is a public field (`spans_of_run` is Rust's `of`),
#     because Mojo has no crate-private visibility; and `heap_bytes` counts
#     what the spans hold (a kept run's end time and list header are 32
#     bytes, a span 4) and not the capacity of the lists.
# =============================================================================

from .profile_base import (
    MAX_RUNS,
    START_SLOTS,
    RunSeries,
)
from .profile import (
    run_spans,
    Profile,
)
from .record import RecordReader, RecordWriter

# The seconds of a run's age one tail span covers.
comptime TAIL_SPAN_SECS: UInt64 = 32
# The tail spans a run's age is cut into from 128 s on; the last runs from its
# start to the run's end.
comptime TAIL_SPANS: Int = 56
# The slots a memory charge is judged at: the start slots of 2 s, then one per
# tail span.
comptime MEMORY_SLOTS: Int = 120

# Milliseconds of one start slot.
comptime _SLOT_MS: UInt64 = 2000
# Milliseconds of age at which the tail begins.
comptime _TAIL_FROM_MS: UInt64 = 128000
# Milliseconds of one tail span.
comptime _SPAN_MS: UInt64 = 32000
# The bytes of a kept run's end time and list header in Rust, and of a span.
comptime _RUN_BYTES: Int = 32
comptime _SPAN_BYTES: Int = 4


def memory_slot(age_ms: UInt64) -> Int:
    """The memory slot `age_ms` falls in: its age over 2 s under 128 s, then
    `START_SLOTS` plus its tail span, the last from its start on."""
    if age_ms < _TAIL_FROM_MS:
        return Int(age_ms // _SLOT_MS)
    var span = (age_ms - _TAIL_FROM_MS) // _SPAN_MS
    if span > UInt64(TAIL_SPANS - 1):
        span = UInt64(TAIL_SPANS - 1)
    return START_SLOTS + Int(span)


@fieldwise_init
struct SlotSpan(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The milliseconds a memory slot covers."""

    var start: UInt64
    """Where the slot starts."""
    var end: Optional[UInt64]
    """Where it ends; None for the last slot, which runs on."""

    def __eq__(self, other: Self) -> Bool:
        if self.start != other.start or Bool(self.end) != Bool(other.end):
            return False
        return (not Bool(self.end)) or self.end.value() == other.end.value()

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def memory_slot_ms(slot: Int) -> SlotSpan:
    """The milliseconds memory slot `slot` covers: where it starts, and where
    it ends (None for the last, which runs on). A slot past the last reads the
    last."""
    var at = slot
    if at > MEMORY_SLOTS - 1:
        at = MEMORY_SLOTS - 1
    if at < START_SLOTS:
        var start = _SLOT_MS * UInt64(at)
        return SlotSpan(start, Optional[UInt64](start + _SLOT_MS))
    var start = _TAIL_FROM_MS + _SPAN_MS * UInt64(at - START_SLOTS)
    if at + 1 < MEMORY_SLOTS:
        return SlotSpan(start, Optional[UInt64](start + _SPAN_MS))
    return SlotSpan(start, None)


def in_curve_slots(row: List[UInt64]) -> List[UInt64]:
    """`row`, a figure at each memory slot (`MEMORY_SLOTS`), as the slots of a
    CPU curve (`CURVE_SLOTS`): its start slots as they are, then one slot from
    128 s on holding the most of its tail spans (0 when it has none)."""
    var out = List[UInt64]()
    var from_128_s = UInt64(0)
    for i in range(len(row)):
        if i < START_SLOTS:
            out.append(row[i])
        elif row[i] > from_128_s:
            from_128_s = row[i]
    out.append(from_128_s)
    return out^


def tail_spans_of(run: RunSeries) -> List[UInt32]:
    """The most `run` held in each tail span it reached, in its unit: empty
    for a run that ended by its 128th second."""
    var held = List[UInt32]()
    var spans = run_spans(run)
    for i in range(len(spans)):
        var end = (spans[i].start + spans[i].secs) * 1000
        var from_ms = spans[i].start * 1000
        if from_ms < _TAIL_FROM_MS:
            from_ms = _TAIL_FROM_MS
        if end <= from_ms:
            continue
        var first = memory_slot(from_ms) - START_SLOTS
        var last = memory_slot(end - 1) - START_SLOTS
        while len(held) <= last:
            held.append(0)
        for s in range(first, last + 1):
            if spans[i].value > held[s]:
                held[s] = spans[i].value
    return held^


@fieldwise_init
struct _SpanRun(Copyable, Movable):
    """A kept run's end time and the spans it held."""

    var ended_ms: UInt64
    var spans: List[UInt32]


struct TailSpans(Copyable, Equatable, Movable):
    """What a class's kept memory runs held span by span after 128 s: each
    run's end time and its spans, the oldest first, kept in step with the
    class's memory profile, which keeps the same runs."""

    var runs: List[_SpanRun]
    """Each kept run's end time and spans, the oldest first."""

    def __init__(out self):
        """No run's spans."""
        self.runs = List[_SpanRun]()

    def learn(mut self, run: RunSeries, ended_ms: UInt64):
        """Learns the spans of `run`, which the class's memory profile has just
        learned as ended at `ended_ms`; the oldest run leaves with it at
        `MAX_RUNS`, as the profile's does."""
        if len(self.runs) == MAX_RUNS:
            _ = self.runs.pop(0)
        self.runs.append(_SpanRun(ended_ms, tail_spans_of(run)))

    def spans_of_run(self, back: Int, ended_ms: UInt64) -> Optional[List[UInt32]]:
        """The spans of the kept run ended at `ended_ms` that is `back` runs
        from the newest the profile keeps (0: the newest), when these spans
        hold that run: their run as many from their newest ended at the same
        time. None when they do not (a run kept before the spans were, or spans
        out of step with the profile)."""
        if back + 1 > len(self.runs):
            return None
        var ours = len(self.runs) - (back + 1)
        if self.runs[ours].ended_ms != ended_ms:
            return None
        return Optional[List[UInt32]](self.runs[ours].spans.copy())

    def len(self) -> Int:
        """Runs whose spans are kept."""
        return len(self.runs)

    def is_empty(self) -> Bool:
        """Whether no run's spans are kept."""
        return len(self.runs) == 0

    def heap_bytes(self) -> Int:
        """The bytes the spans hold outside themselves: each run's end time and
        list header (32 bytes) and its spans (4 bytes each). At most
        `MAX_RUNS` runs of `TAIL_SPANS` spans each."""
        var spans = 0
        for i in range(len(self.runs)):
            spans += len(self.runs[i].spans) * _SPAN_BYTES
        return len(self.runs) * _RUN_BYTES + spans

    def write(self, mut out: RecordWriter):
        """Writes the stored form (`StoredTailSpans`): each run's end time and
        its spans, the oldest first."""
        out.list_len(len(self.runs))
        for i in range(len(self.runs)):
            out.varint(self.runs[i].ended_ms)
            out.list_len(len(self.runs[i].spans))
            for s in range(len(self.runs[i].spans)):
                out.varint(UInt64(self.runs[i].spans[s]))

    @staticmethod
    def read(mut input: RecordReader) -> Optional[Self]:
        """Reads spans `TailSpans.write` wrote: at most `MAX_RUNS` runs of
        `TAIL_SPANS` spans; None when the reader could not."""
        var out = Self()
        var count = input.list_len(MAX_RUNS)
        for _ in range(count):
            var ended_ms = input.varint()
            var n = input.list_len(TAIL_SPANS)
            var spans = List[UInt32]()
            for _ in range(n):
                spans.append(input.u32())
            out.runs.append(_SpanRun(ended_ms, spans^))
        if not input.ok():
            return None
        return Optional[Self](out^)

    def __eq__(self, other: Self) -> Bool:
        if len(self.runs) != len(other.runs):
            return False
        for i in range(len(self.runs)):
            if self.runs[i].ended_ms != other.runs[i].ended_ms:
                return False
            if len(self.runs[i].spans) != len(other.runs[i].spans):
                return False
            for s in range(len(self.runs[i].spans)):
                if self.runs[i].spans[s] != other.runs[i].spans[s]:
                    return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct HeldRun(Copyable, Movable):
    """What a kept run held at each memory slot it reached, with its decay
    weight."""

    var weight: UInt128
    """The run's decay weight at the time asked."""
    var held: List[UInt32]
    """Its value at each start slot it reached, then the most it held in each
    tail span it reached."""


def held_by_slot(profile: Profile, at_ms: UInt64, spans: TailSpans) -> List[HeldRun]:
    """What each kept run of `profile` held at each memory slot it reached
    (`memory_slot`), with its decay weight at `at_ms`, the oldest kept run
    first: its value at each start slot it reached, then the most it held in
    each tail span it reached, as `spans` hold it, or, for a run they do not
    hold, its peak after 128 s in each span its seconds past 128 reached."""
    var weights = profile.weights(at_ms)
    var kept = len(profile.kept)
    var out = List[HeldRun]()
    for at in range(kept):
        var back = kept - 1 - at
        var run_secs = profile.kept[at].tail_secs
        var whole = run_secs // TAIL_SPAN_SECS
        if run_secs % TAIL_SPAN_SECS != 0:
            whole += 1
        var reached = TAIL_SPANS
        if whole < UInt64(TAIL_SPANS):
            reached = Int(whole)
        var held = profile.kept[at].slots.copy()
        var tail = spans.spans_of_run(back, profile.kept[at].ended_ms)
        if tail:
            held.extend(tail.value().copy())
        else:
            for _ in range(reached):
                held.append(profile.kept[at].tail_peak)
        out.append(HeldRun(UInt128(weights[at]), held^))
    return out^
