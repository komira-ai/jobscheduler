# =============================================================================
# sizes_class.mojo: the profiles a class learns in shadow and on: the mode that
# says whether the history learns them (`Curves`), what one class has learned
# (`ClassProfile`), and the figures its check line logs of its CPU curve
# (`Measured`).
#
# The port of `crates/js-sched-placer/src/sizes_profile.rs`: `Curves` and
# `ClassProfile` (lines 100-280), and `Measured` of `sizes_profile_part.rs`
# (lines 95-111), which needs the class. `Profiles`, the learner, is
# `sizes_profile.mojo`.
#
# Differences from Rust:
# - `Curves` is a struct of one byte with the constants `Curves.Off`,
#   `Curves.Shadow` and `Curves.On`; `Curves.default()` is `Curves.Off`.
# - `ClassProfile.of_stored` copies what it takes from the stored class. The
#   private `memory_runs` of Rust, the memory profile and its spans as a pair, is
#   not ported: a memory curve is read from the two fields.
# - `ClassProfile.hold_out` takes the memory series as the `Read` the learner
#   holds.
# =============================================================================

from js_sizing import (
    CPU_UNIT,
    HeldOut,
    HeldOutWindow,
    MEMORY_UNIT,
    MemoryChecks,
    MemoryCurve,
    Profile,
    Run,
    RunCurves,
    SeriesWindow,
    StoredClass,
    StoredMemoryChecks,
    StoredTailSpans,
    TailSpans,
)

from js_placer.sizes_profile_part import series_of
from js_placer.sizes_profile_read import Read


struct Curves(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether the history learns profiles, and whether it books from them: the
    server's `--placement-curves`. Placement is the same with `Curves.Off` and
    `Curves.Shadow`; `Curves.On` books a class that has kept a run by its
    curve."""

    var _v: UInt8

    # Learns nothing and logs nothing.
    comptime Off = Curves(0)
    # Learns a CPU and a memory profile for each class and logs one line for
    # each run it checks while serving; projects each host's memory by its
    # jobs' memory curves and records where a booking that followed them would
    # have placed a job differently; and logs one line for each queued job that
    # `Curves.On` would place on another host, or on none, than the flat
    # placement it makes, placing nothing differently itself.
    comptime Shadow = Curves(1)
    # Learns and logs as `Curves.Shadow` does, and books a class that has kept
    # a run by its CPU curve on the curve hosts.
    comptime On = Curves(2)

    def __init__(out self, v: UInt8):
        """The mode numbered `v` (the constants name the valid ones)."""
        self._v = v

    @staticmethod
    def default() -> Self:
        """The mode a history starts in: `Curves.Off`."""
        return Self(0)

    def as_str(self) -> String:
        """The word the server's flag and file give this mode: `off`, `shadow`
        or `on`."""
        if self._v == 0:
            return "off"
        if self._v == 1:
            return "shadow"
        return "on"

    @staticmethod
    def parse(word: String) -> Optional[Self]:
        """The mode `word` names: exactly `off`, `shadow` or `on`; None for any
        other."""
        if word == "off":
            return Optional[Self](Self(0))
        if word == "shadow":
            return Optional[Self](Self(1))
        if word == "on":
            return Optional[Self](Self(2))
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the mode's name as `as_str` gives it."""
        writer.write(self.as_str())


@fieldwise_init
struct ClassProfile(Copyable, Movable):
    """What one class has learned: a profile of its CPU and one of its memory,
    and when its latest run ended."""

    var cpu: Profile
    """The CPU profile, in sixteenths of a core."""
    var cpu_curves: RunCurves
    """The series each run the CPU profile keeps recorded, in step with it."""
    var series: SeriesWindow
    """Whether each of the class's last runs carried a usable CPU series
    (check 4)."""
    var memory: Profile
    """The memory profile, in MiB."""
    var memory_curves: RunCurves
    """The series each run the memory profile keeps recorded, in step with it."""
    var memory_spans: TailSpans
    """What each run the memory profile keeps held in each span of 32 s after
    128 s, in step with it: what its memory curve charges a job in its tail
    by."""
    var held_out: HeldOut
    """Whether each of the class's last scored runs held more memory than it was
    charged (check 3 of `docs/design/memory-over-time.md`, section 4)."""
    var memory_series: SeriesWindow
    """Whether each of the class's last runs recorded a whole memory series
    (memory check 5)."""
    var scored: HeldOutWindow
    """How each of the class's last successful runs did against the memory
    curve the class had before it, and each run its host's memory ended against
    its booking (memory checks 3 and 4)."""
    var last_ended_ms: UInt64
    """The end of the latest run taught or checked, in milliseconds since the
    epoch."""

    @staticmethod
    def new() -> Self:
        """A class that has seen no run."""
        return Self(
            Profile(CPU_UNIT),
            RunCurves(),
            SeriesWindow(),
            Profile(MEMORY_UNIT),
            RunCurves(),
            TailSpans(),
            HeldOut(),
            SeriesWindow(),
            HeldOutWindow(),
            0,
        )

    def stored(self) -> StoredClass:
        """What this class learned, as a server keeps it in its store."""
        return StoredClass(
            self.cpu.copy(),
            self.series.copy(),
            self.memory.copy(),
            self.held_out.copy(),
            self.last_ended_ms,
        )

    @staticmethod
    def of_stored(stored: StoredClass) -> Self:
        """The class a server kept as `stored`."""
        return Self(
            stored.cpu.copy(),
            RunCurves(),
            stored.series.copy(),
            stored.memory.copy(),
            RunCurves(),
            TailSpans(),
            stored.held_out.copy(),
            SeriesWindow(),
            HeldOutWindow(),
            stored.last_ended_ms,
        )

    def stored_memory(self) -> StoredMemoryChecks:
        """What the class's memory checks measured, as a server keeps it beside
        the class's `StoredClass` (a row of its own, `sizes_stored`)."""
        return StoredMemoryChecks(self.memory_series.copy(), self.scored.copy())

    def take_memory(mut self, stored: StoredMemoryChecks):
        """Takes the memory checks a server kept for the class as `stored`, in
        place of its own."""
        self.memory_series = stored.series.copy()
        self.scored = stored.scored.copy()

    def stored_spans(self) -> StoredTailSpans:
        """What the class's memory runs held span by span after 128 s, as a
        server keeps it beside the class's `StoredClass` (a row of its own,
        `sizes_stored`)."""
        return StoredTailSpans(self.memory_spans.copy())

    def take_spans(mut self, stored: StoredTailSpans):
        """Takes the spans a server kept for the class as `stored`, in place of
        its own. Spans out of step with the memory profile are read for no run
        (`TailSpans`)."""
        self.memory_spans = stored.spans.copy()

    def memory_checks(self) -> MemoryChecks:
        """The class's six memory checks, as they measure its memory curve."""
        return MemoryChecks.of(self.memory, self.memory_series, self.scored)

    def hold_out(mut self, memory: Optional[Read], run: Run, ended_ms: UInt64):
        """Scores the run `memory` records (`run` as the estimator takes it,
        ended at `ended_ms`) against the memory curve the class has before it
        learns the run, read with the run's own flat booking: whether its series
        stayed within the remaining maximum (check 3) and its exact peak within
        the age-0 charge (check 4). A class with no curve yet, a run with no
        whole series and a run with no peak pass the check they cannot be
        scored by."""
        # A run booked no memory (a whole host) has no flat to hold the curve to.
        var flat = run.booked_memory_bytes
        if flat == 0:
            flat = UInt64.MAX
        var curve = MemoryCurve.from_first_run(self.memory, self.memory_spans, flat, ended_ms)
        var held = True
        var under_peak = True
        if curve:
            if memory and not memory.value().partial:
                held = not curve.value().misses(series_of(memory.value()))
            if run.peak_memory_bytes:
                under_peak = run.peak_memory_bytes.value() <= curve.value().age0()
        self.scored.push(held, under_peak)


@fieldwise_init
struct Measured(Copyable, ImplicitlyCopyable, Movable):
    """What a class's check line says of its CPU curve after the run, beside the
    run's own check: the measurements checks 3 and 4 are taken from, for
    tuning."""

    var overruns: Int
    """Its last scored runs that overran their predicted peak (check 3)."""
    var usable: Int
    """Its last runs whose CPU series was usable (check 4)."""

    @staticmethod
    def of(class_: ClassProfile) -> Self:
        """The measurements of `class_`."""
        return Self(class_.cpu.overruns(), class_.series.usable())
