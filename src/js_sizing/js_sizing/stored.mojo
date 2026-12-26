# =============================================================================
# stored.mojo: the stored forms of what one class's profiles learned
# (`StoredClass`), of what its memory checks measured (`StoredMemoryChecks`)
# and of what its kept memory runs held span by span (`StoredTailSpans`).
#
# The port of `StoredClass`, `StoredMemoryChecks` and `StoredTailSpans` of
# `crates/js-sizing/src/stored.rs`. (The stored form of a `Key` is in `key`.)
# What a server keeps in
# its state store beside each summary's own stored form, so that the next server
# books every class from its first pass as the last one did.
#
# Each is a version byte and then its fields in order, in the record format of
# `record`: an integer as an unsigned LEB128 varint, a flag as one byte, 0 or 1,
# a list as its length and its items. The same value always encodes to the same
# bytes, and a record decodes only when it is exactly the bytes its value
# encodes to: another version, a record cut short or followed by more bytes, an
# integer not in its shortest form or past its type, a flag other than 0 or 1,
# and a list longer than the value keeps (more than `MAX_RUNS` runs,
# `START_SLOTS` slots, `CHECK_RUNS` checks or `TAIL_SPANS` spans) all decode to
# None.
#
# A class's series of its kept runs (`StoredRunCurves`) is such a record: for CPU
# and then for memory, the period in seconds and a list of at most `MAX_RUNS`
# runs, each its end time, granularity in seconds, length in milliseconds and a
# list of its points.
#
# Why these live in their own module and not in `record`: they build on
# `Profile` and the windows, which build on `record`.
# =============================================================================

from .curve import SeriesWindow
from .memory_checks import HeldOutWindow
from .memory_curve import HeldOut
from .profile_base import (
    CPU_UNIT,
    MEMORY_UNIT,
)
from .profile import (
    Profile,
)
from .record import RecordReader, RecordWriter, same_bytes
from .run_curves import RunCurves
from .tail_spans import TailSpans

# The version byte of a stored `StoredClass`.
comptime CLASS_VERSION: UInt8 = 1
# The version byte of a stored `StoredMemoryChecks`.
comptime MEMORY_CHECKS_VERSION: UInt8 = 1
# The version byte of a stored `StoredTailSpans`.
comptime TAIL_SPANS_VERSION: UInt8 = 1
# The version byte of a stored `StoredRunCurves`.
comptime RUN_CURVES_VERSION: UInt8 = 1


struct StoredClass(Copyable, Equatable, Movable):
    """What one class's profiles learned, as a server keeps it: its CPU profile
    (in `CPU_UNIT`), whether each of its last runs carried a usable CPU series,
    its memory profile (in `MEMORY_UNIT`), whether each of its last scored runs
    held more memory than it was charged, and when its latest run ended, in
    milliseconds since the epoch."""

    var cpu: Profile
    """The CPU profile; decoded in `CPU_UNIT`."""
    var series: SeriesWindow
    """Check 4's window: whether each of the last runs carried a usable CPU
    series."""
    var memory: Profile
    """The memory profile; decoded in `MEMORY_UNIT`."""
    var held_out: HeldOut
    """Check 3's window: whether each of the last scored runs held more than
    its charge."""
    var last_ended_ms: UInt64
    """When the class's latest run ended, in milliseconds since the epoch."""

    def __init__(
        out self,
        var cpu: Profile,
        var series: SeriesWindow,
        var memory: Profile,
        var held_out: HeldOut,
        last_ended_ms: UInt64,
    ):
        """A class of these profiles and windows."""
        self.cpu = cpu^
        self.series = series^
        self.memory = memory^
        self.held_out = held_out^
        self.last_ended_ms = last_ended_ms

    def encode(self) -> List[UInt8]:
        """The stored form: a version byte and the fields in order."""
        var out = RecordWriter(CLASS_VERSION)
        self.cpu.write(out)
        self.series.write(out)
        self.memory.write(out)
        self.held_out.write(out)
        out.varint(self.last_ended_ms)
        return out.bytes.copy()

    @staticmethod
    def decode(bytes: List[UInt8]) -> Optional[Self]:
        """The class `bytes` hold, its CPU profile in `CPU_UNIT` and its
        memory profile in `MEMORY_UNIT`; None for anything that is not exactly
        such a record."""
        if len(bytes) == 0:
            return None
        var input = RecordReader(bytes, 1)
        var cpu = Profile.read(CPU_UNIT, input)
        if not cpu:
            return None
        var series = SeriesWindow.read(input)
        if not series:
            return None
        var memory = Profile.read(MEMORY_UNIT, input)
        if not memory:
            return None
        var held_out = HeldOut.read(input)
        if not held_out:
            return None
        var last_ended_ms = input.varint()
        if not input.ok():
            return None
        var stored_class = Self(cpu.take(), series.take(), memory.take(), held_out.take(), last_ended_ms)
        if not same_bytes(stored_class.encode(), bytes):
            return None
        return Optional[Self](stored_class^)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu == other.cpu
            and self.series == other.series
            and self.memory == other.memory
            and self.held_out == other.held_out
            and self.last_ended_ms == other.last_ended_ms
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct StoredMemoryChecks(Copyable, Equatable, Movable):
    """What one class's memory checks measured, as a server keeps it beside the
    class's `StoredClass`: whether each of its last runs recorded a whole
    memory series (check 5), and how each did against the memory curve its
    class had before it (checks 3 and 4). A record of its own, so a server of a
    build before it, which reads no such record, keeps the class's profiles."""

    var series: SeriesWindow
    """Check 5's window: whether each of the last runs recorded a whole memory
    series."""
    var scored: HeldOutWindow
    """Checks 3 and 4's window: how each of the last runs did against the curve
    before it."""

    def __init__(out self):
        """Checks that never ran."""
        self.series = SeriesWindow()
        self.scored = HeldOutWindow()

    def __init__(out self, var series: SeriesWindow, var scored: HeldOutWindow):
        """Checks of these windows."""
        self.series = series^
        self.scored = scored^

    def encode(self) -> List[UInt8]:
        """The stored form: a version byte and the two windows in order."""
        var out = RecordWriter(MEMORY_CHECKS_VERSION)
        self.series.write(out)
        self.scored.write(out)
        return out.bytes.copy()

    @staticmethod
    def decode(bytes: List[UInt8]) -> Optional[Self]:
        """The windows `bytes` hold; None for anything that is not exactly such
        a record."""
        if len(bytes) == 0:
            return None
        var input = RecordReader(bytes, 1)
        var series = SeriesWindow.read(input)
        if not series:
            return None
        var scored = HeldOutWindow.read(input)
        if not scored:
            return None
        var checks = Self(series.take(), scored.take())
        if not same_bytes(checks.encode(), bytes):
            return None
        return Optional[Self](checks^)

    def __eq__(self, other: Self) -> Bool:
        return self.series == other.series and self.scored == other.scored

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct StoredTailSpans(Copyable, Equatable, Movable):
    """What one class's kept memory runs held span by span after 128 s
    (`TailSpans`), as a server keeps it beside the class's `StoredClass`. A
    record of its own, so a server of a build before it, which reads no such
    record, keeps the class's profiles, and a class with no such record (one a
    server of such a build wrote) charges each of its runs its peak after 128 s
    in every span it reached."""

    var spans: TailSpans
    """Each kept memory run's end time and spans, the oldest first."""

    def __init__(out self):
        """No run's spans."""
        self.spans = TailSpans()

    def __init__(out self, var spans: TailSpans):
        """These spans."""
        self.spans = spans^

    def encode(self) -> List[UInt8]:
        """The stored form: a version byte, then each run's end time and the
        list of its spans, the oldest run first."""
        var out = RecordWriter(TAIL_SPANS_VERSION)
        self.spans.write(out)
        return out.bytes.copy()

    @staticmethod
    def decode(bytes: List[UInt8]) -> Optional[Self]:
        """The spans `bytes` hold; None for anything that is not exactly such a
        record, of more than `MAX_RUNS` runs or a run of more than `TAIL_SPANS`
        spans."""
        if len(bytes) == 0:
            return None
        var input = RecordReader(bytes, 1)
        var spans = TailSpans.read(input)
        if not spans:
            return None
        var stored = Self(spans.take())
        if not same_bytes(stored.encode(), bytes):
            return None
        return Optional[Self](stored^)

    def __eq__(self, other: Self) -> Bool:
        return self.spans == other.spans

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct StoredRunCurves(Copyable, Equatable, Movable):
    """The series of what one class's kept runs used, per resource
    (`RunCurves`), as a server keeps it beside the class's `StoredClass`. A
    record of its own, so a server of a build before it, which reads no such
    record, keeps the class's profiles, and a class with no such record (one a
    server of such a build wrote) has its curve converted from its profiles
    (`completed`)."""

    var cpu: RunCurves
    """The CPU runs' series, in sixteenths of a core."""
    var memory: RunCurves
    """The memory runs' series, in MiB."""

    def __init__(out self):
        """No run's series, for either resource."""
        self.cpu = RunCurves()
        self.memory = RunCurves()

    def __init__(out self, var cpu: RunCurves, var memory: RunCurves):
        """These series."""
        self.cpu = cpu^
        self.memory = memory^

    def encode(self) -> List[UInt8]:
        """The stored form: a version byte, then for CPU and for memory the
        period in seconds the runs are read at and each kept run's end time,
        granularity, length in milliseconds and points, the oldest run first."""
        var out = RecordWriter(RUN_CURVES_VERSION)
        self.cpu.write(out)
        self.memory.write(out)
        return out.bytes.copy()

    @staticmethod
    def decode(bytes: List[UInt8]) -> Optional[Self]:
        """The series `bytes` hold; None for anything that is not exactly such
        a record, of more than `MAX_RUNS` runs a resource, a run of no point or
        of more than `MAX_POINTS`, a granularity that is not a power of two (or
        past 2^15 seconds), a length outside its last point's span, or a period
        the runs do not give."""
        if len(bytes) == 0:
            return None
        var input = RecordReader(bytes, 1)
        var cpu = RunCurves.read(input)
        if not cpu:
            return None
        var memory = RunCurves.read(input)
        if not memory:
            return None
        var stored = Self(cpu.take(), memory.take())
        if not same_bytes(stored.encode(), bytes):
            return None
        return Optional[Self](stored^)

    def __eq__(self, other: Self) -> Bool:
        return self.cpu == other.cpu and self.memory == other.memory

    def __ne__(self, other: Self) -> Bool:
        return not self == other
