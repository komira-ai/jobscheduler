# =============================================================================
# open_files_learned.mojo: the open files a job that asks for none is charged,
# learned from its class's runs.
#
# The port of crates/js-sched-placer/src/open_files_learned.rs (`RUNS_KEPT`,
# `LearnedOpenFiles` and `bounds_of`).
#
# A run's result reports the most open files its processes held together at one
# sample (a Mac's native job). The last `RUNS_KEPT` such peaks of each class
# (`key_of`) are kept, whatever the run's outcome (a peak of zero says nothing
# and is not kept); they are not stored. A job whose needs ask for no open files
# is walked asking for its class's learned charge: the largest of the peaks
# kept, plus a quarter, at least the largest default of the hosts offered to
# the pass and held to the most one job may be charged on any host offered.
#
# Differences from Rust:
#   - The peaks of a class are a `List[UInt64]` whose index 0 is dropped past
#     `RUNS_KEPT`, where Rust has a `VecDeque`; the classes are a
#     `js_sched.ordered.OrderedMap`.
#   - `bounds_of` takes a `List[OpenHost]` where Rust takes an iterator over
#     `&OpenHost`; the bounds are a `Tuple[UInt64, UInt64]` of floor and
#     ceiling.
#   - `Engine::sized_job` and `Engine::learn_open_files`, which call these on
#     the engine's fields, are not ported.
# =============================================================================

from js_jobs import JobRecord, Needs
from js_sched.ordered import OrderedMap
from js_sizing import Key
from js_types import MAX_OPEN_FILES, MIN_OPEN_FILES

from ._arith import div_ceil, sat_add
from .room import OpenHost
from .sizes_base import key_of


# The runs of a class whose peaks are kept.
comptime RUNS_KEPT: Int = 16


struct LearnedOpenFiles(Copyable, Movable):
    """The last peaks of open files of each class's runs."""

    var peaks: OrderedMap[Key, List[UInt64]]
    """The peaks kept of each class, the oldest first."""

    def __init__(out self):
        """No class has a peak kept."""
        self.peaks = OrderedMap[Key, List[UInt64]]()

    def learn(mut self, job: JobRecord):
        """Keeps the open-file peak `job`'s result reports under its class,
        dropping the class's oldest when it keeps `RUNS_KEPT`; a job whose
        result reports none keeps nothing."""
        if not job.result:
            return
        if not job.result.value().usage:
            return
        var reported = job.result.value().usage.value().peak_open_files
        if not reported or reported.value() == 0:
            return
        var key = key_of(job)
        var peaks = List[UInt64]()
        var kept = self.peaks.get(key)
        if kept:
            peaks = kept.take()
        if len(peaks) == RUNS_KEPT:
            _ = peaks.pop(0)
        peaks.append(reported.value())
        self.peaks.insert(key^, peaks^)

    def charge(self, job: JobRecord, bounds: Optional[Tuple[UInt64, UInt64]]) -> Optional[UInt64]:
        """The charge `job`'s class has learned, held to `bounds` (the floor,
        then the ceiling): the largest peak kept plus a quarter, from
        `MIN_OPEN_FILES` to `MAX_OPEN_FILES`, at least the floor and at most the
        ceiling (the ceiling wins); none when it keeps none."""
        var kept = self.peaks.get(key_of(job))
        if not kept or len(kept.value()) == 0:
            return Optional[UInt64]()
        var peaks = kept.take()
        var largest = peaks[0]
        for i in range(len(peaks)):
            if peaks[i] > largest:
                largest = peaks[i]
        var charge = sat_add(largest, div_ceil(largest, 4))
        if charge < MIN_OPEN_FILES:
            charge = MIN_OPEN_FILES
        if charge > MAX_OPEN_FILES:
            charge = MAX_OPEN_FILES
        if not bounds:
            return Optional[UInt64](charge)
        var floor = bounds.value()[0]
        var ceiling = bounds.value()[1]
        if ceiling < MIN_OPEN_FILES:
            ceiling = MIN_OPEN_FILES
        if charge < floor:
            charge = floor
        if charge > ceiling:
            charge = ceiling
        return Optional[UInt64](charge)

    def sized(self, var job: JobRecord, bounds: Optional[Tuple[UInt64, UInt64]]) -> JobRecord:
        """`job` asking for its class's learned charge, held to `bounds`, when
        its needs ask for a share and no open files and the class has learned
        one; else `job` as it is."""
        if not job.spec.needs.is_shape():
            return job^
        var resources = job.spec.needs.resources()
        if resources.open_files() != 0:
            return job^
        var charge = self.charge(job, bounds)
        if charge:
            job.spec.needs = Needs.shape(resources^.with_open_files(charge.value()))
        return job^


def bounds_of(open: List[OpenHost]) -> Optional[Tuple[UInt64, UInt64]]:
    """The bounds of a learned charge on the hosts `open`: the largest default
    of their open-file tables, and the most one job may be charged on any of
    them; none when no host books open files."""
    var found = False
    var floor = UInt64(0)
    var ceiling = UInt64(0)
    for i in range(len(open)):
        if not open[i].open_files:
            continue
        var table = open[i].open_files.value().copy()
        if not found:
            floor = table.default()
            ceiling = table.per_job()
            found = True
        else:
            if table.default() > floor:
                floor = table.default()
            if table.per_job() > ceiling:
                ceiling = table.per_job()
    if not found:
        return Optional[Tuple[UInt64, UInt64]]()
    return Optional[Tuple[UInt64, UInt64]](Tuple[UInt64, UInt64](floor, ceiling))
