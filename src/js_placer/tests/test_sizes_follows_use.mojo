# Ported from crates/js-sched-placer/src/sizes_follows_use_tests.rs (all six of its tests are here).
#
# A class's memory booking follows what its own runs used: from its first measured run it
# books its own largest recent peak with the margin (`1.2 x` plus 128 MiB, at least 1 GiB),
# not the largest peak of its kind or client nor the cold size, and a run that used more than
# its booking raises the next booking at once. The host is a build farm's (88 cores and
# 251 GiB) and the cold memory the 16 GiB a farm may still set, so a booking at the cold size
# is told apart from every other.
#
# Differences from the Rust file: a `Duration` is nanoseconds; the peak closure of
# `target_runs` is a list of the peaks of runs 0..n, built by `_flat` or `_usual`.

from std.testing import assert_equal, assert_true

from js_jobs import Booked, CpuPeak, JobEnd, JobRecord, JobSpec, Output, SizedFrom
from js_sizing import Day
from js_types import Labels, SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL, TextMap
from js_types.sched import Resources as Capacity

from js_placer import (
    ColdSize,
    JobSizes,
    bounds_of,
    key_of,
    observe,
    set_bounds,
    sized_from,
)
from js_placer.testing import Tables, spec_of
from js_placer.testing_sizes import (
    GIB,
    MIB,
    booked,
    capacity,
    needs,
    output,
    queued,
    queued_by,
    ran_for,
    size,
)

# The farm's host: 88 cores and 251 GiB.
comptime HOST_CPU: UInt64 = 88_000
comptime HOST_MEMORY: UInt64 = 251 * GIB

# The cold size of these tests: 22 cores and 16 GiB.
comptime COLD = ColdSize(22_000, 16 * GIB)

# The kind of every step here.
comptime KIND = "env.bash.build.kind"


def _secs(n: UInt64) -> UInt64:
    """A duration of `n` seconds, in nanoseconds."""
    return n * 1_000_000_000


# The spec of a step of the target `class`, of `KIND`, that books nothing.
def _step_spec(class_: String) raises -> JobSpec:
    var spec = spec_of(needs(0, 0), 600)
    var labels = TextMap()
    _ = labels.insert(String(SIZE_CLASS_LABEL), class_)
    _ = labels.insert(String(SIZE_FALLBACK_LABEL), String(KIND))
    spec.labels = Labels.from_caller(labels)
    return spec^


@fieldwise_init
struct _Run(Copyable, Movable):
    """One run of a target: the ended job and the booking it ran under."""

    var job: JobRecord
    var at: Booked


# An exit with code 0 after `wall_ns` that peaked at `peak` bytes and used a core, on average
# and at its busiest (its five-second CPU peak is a core too).
def _one_core(peak: UInt64, wall_ns: UInt64) -> JobEnd:
    var out = output(peak, wall_ns)
    var usage = out.usage.value().copy()
    usage.cpu_peak = Optional[CpuPeak](CpuPeak(1000, 5_000_000))
    var kept = Output()
    kept.usage = Optional(usage^)
    return JobEnd.exited(0, kept^)


def _flat(n: Int, peak: UInt64) -> List[UInt64]:
    """The peaks of `n` runs that all peak at `peak`."""
    var out = List[UInt64]()
    for _ in range(n):
        out.append(peak)
    return out^


# `n` runs of the target `class_`, each booked 4 cores and `booking` bytes, peaking at
# `peaks[run]` bytes over `wall_ns` and using a core on average; ids `<class>-<prefix><n>`.
def _target_runs(
    mut tables: Tables,
    class_: String,
    prefix: String,
    n: Int,
    booking: UInt64,
    wall_ns: UInt64,
    peaks: List[UInt64],
) raises -> List[_Run]:
    var out = List[_Run]()
    for run in range(n):
        var id = class_ + "-" + prefix + String(run)
        var at = booked(4000, booking)
        var end = _one_core(peaks[run], wall_ns)
        var job = ran_for(
            tables, id, Optional[String](), _step_spec(class_), at, end^, wall_ns
        )
        out.append(_Run(job^, at))
    return out^


# Sizes over one farm host with the cold size `COLD`, taught `runs` with what each booked.
def _farm_taught(runs: List[_Run]) raises -> JobSizes:
    var sizes = JobSizes.with_cold(COLD)
    var caps = List[Capacity]()
    caps.append(capacity(HOST_CPU, HOST_MEMORY))
    set_bounds(sizes, bounds_of(caps))
    for i in range(len(runs)):
        assert_true(
            observe(sizes, runs[i].job, runs[i].at),
            String(runs[i].job.id.as_str(), " teaches a run"),
        )
    return sizes^


@fieldwise_init
struct _Next(Copyable, Movable):
    """What `_next` answers: the CPU, the memory and the source of a booking."""

    var cpu: UInt64
    var memory: UInt64
    var from_: SizedFrom


# The CPU, memory and source `sizes` books for the next step of `class_` on day 0.
def _next(sizes: JobSizes, class_: String) raises -> _Next:
    var job = queued(class_ + "-next", _step_spec(class_))
    var booking = size(sizes, job)
    return _Next(booking[0], booking[1], sized_from(sizes, job, Day(0)).value())


# A large target of `KIND` (a compile that peaks at 9.3 GB) run three times at the cold
# size: what holds a young target of the kind at its peak when the kind's largest sizes it.
def _large_target(mut tables: Tables) raises -> List[_Run]:
    return _target_runs(
        tables, "big.build", "r", 3, 16 * GIB, _secs(300), _flat(3, 9_340_407_808)
    )


# Asserts that a class of tiny jobs (a link step that peaks at 10 MB) books its own peak with
# the margin, the least booking (1 GiB, `class`), from its first run on, beside a large
# target of its kind that books 10.75 GiB: a run under a second as much as one of ten, and
# with five or more runs whose peaks are spread (10 MB and 50 MB, over four times apart).
# A run under a second gives no CPU sample, so such a class books its kind's CPU. Catches a
# young class booked its kind's largest peak (10.75 GiB), a run under a second taught nothing
# (the class young for ever), and a class with spread peaks booked the cold 16 GiB.
def test_a_class_of_tiny_jobs_books_near_its_peak_from_its_first_run_not_its_kind_or_the_cold_size() raises:
    var tables = Tables()
    var runs = _large_target(tables)
    var sizes = _farm_taught(runs)
    var big = _next(sizes, "big.build")
    assert_equal(big.cpu, 1000)
    assert_equal(big.memory, 43 * 256 * MIB)
    assert_true(big.from_ == SizedFrom.Class)
    var link = _next(sizes, "link.build")
    assert_equal(link.cpu, 1000, "never seen: its kind's largest")
    assert_equal(link.memory, 43 * 256 * MIB, "never seen: its kind's largest")
    assert_true(link.from_ == SizedFrom.Fallback, "never seen: its kind's largest")
    var brief = UInt64(400_000_000)
    runs.extend(
        _target_runs(
            tables, "link.build", "brief", 1, 16 * GIB, brief, _flat(1, 10_000_000)
        )
    )
    sizes = _farm_taught(runs)
    link = _next(sizes, "link.build")
    var why = "one run under a second: its own peak, its kind's CPU"
    assert_equal(link.cpu, 1000, why)
    assert_equal(link.memory, GIB, why)
    assert_true(link.from_ == SizedFrom.Class, why)
    var spread = _flat(8, 10_000_000)
    spread[7] = 50_000_000
    runs.extend(
        _target_runs(tables, "link.build", "spread", 8, 16 * GIB, _secs(10), spread^)
    )
    sizes = _farm_taught(runs)
    var summary = sizes.summaries.get(key_of(queued("probe", _step_spec("link.build"))))
    assert_true(Bool(summary))
    assert_true(summary.value().mixed(), "50 MB is over four times the median 10 MB")
    assert_equal(
        _next(sizes, "link.build").memory, GIB, "nine runs, spread: its own peak"
    )


# Asserts that one large target of a kind does not raise the other targets of the kind: beside
# a compile that peaks at 9.3 GB (booked 10.75 GiB), a target whose run peaked at 2.8 GB books
# 3.5 GiB, and each of twenty targets whose run peaked at 300 MB books 1 GiB, all `class`. So
# the twenty-two book 34.25 GiB together where, each held at the kind's largest (10.75 GiB),
# they booked 236.5 GiB. Catches a target with runs of its own held at its kind's largest
# peak.
def test_one_large_target_in_a_kind_does_not_raise_the_others() raises:
    var tables = Tables()
    var runs = _large_target(tables)
    var wall = _secs(60)
    runs.extend(
        _target_runs(tables, "sql.build", "r", 1, 16 * GIB, wall, _flat(1, 2_800_000_000))
    )
    var small = List[String]()
    for n in range(20):
        small.append(String("small", n, ".build"))
    for i in range(len(small)):
        runs.extend(
            _target_runs(tables, small[i], "r", 1, 16 * GIB, wall, _flat(1, 300_000_000))
        )
    var sizes = _farm_taught(runs)
    var sql = _next(sizes, "sql.build")
    assert_equal(sql.memory, 14 * 256 * MIB)
    assert_true(sql.from_ == SizedFrom.Class)
    var total = sql.memory + _next(sizes, "big.build").memory
    for i in range(len(small)):
        var one = _next(sizes, small[i])
        assert_equal(one.memory, GIB, small[i])
        assert_true(one.from_ == SizedFrom.Class, small[i])
        total += one.memory
    assert_equal(total, 137 * 256 * MIB, "34.25 GiB for 22 jobs")


# Asserts that a class never seen, of a kind never seen, whose client has no run, books the
# cold size (22 cores and 16 GiB, `cold`), and that under another client, whose runs are
# their own history, the same class is still cold although this client's kind has runs.
# Catches a class never seen booked from another client's runs, or below the cold size.
def test_a_class_never_seen_still_books_the_cold_size() raises:
    var tables = Tables()
    var sizes = _farm_taught(_large_target(tables))
    var stranger = queued_by(
        Optional[String]("stranger"), "new-next", _step_spec("new.build")
    )
    var booking = size(sizes, stranger)
    assert_equal(booking[0], 22_000)
    assert_equal(booking[1], 16 * GIB)
    var from_ = sized_from(sizes, stranger, Day(0))
    assert_true(Bool(from_) and from_.value() == SizedFrom.Cold)
    var empty = _farm_taught(List[_Run]())
    var fresh = _next(empty, "new.build")
    assert_equal(fresh.cpu, 22_000)
    assert_equal(fresh.memory, 16 * GIB)
    assert_true(fresh.from_ == SizedFrom.Cold)


# Asserts that a run that used more than its booking raises the next booking at once while
# it is one of fewer than 20 runs of its class, and is taught as the success it was, with no floor (from
# 20 runs on, `a_mature_target_is_raised_by_a_second_run_above_its_booking_not_the_first`):
# a class whose five runs peaked at 1 GB books
# 1.25 GiB; one run of it that peaked at 6 GiB under that 1.25 GiB booking (the booking is no
# limit, so the run went on and ended with exit 0) books the next job 7.5 GiB, and a run at
# exactly its booking books its peak with the margin (1.75 GiB), not the booking. Catches a
# run above its booking taken as one held at a limit (`min(peak, booking)`, which leaves the
# class at a booking its jobs outgrow) and a success taught as a kill.
def test_a_job_that_used_more_than_its_booking_raises_the_next_booking_at_once() raises:
    var tables = Tables()
    var wall = _secs(60)
    var runs = _target_runs(
        tables, "grow.build", "r", 5, 16 * GIB, wall, _flat(5, 1_000_000_000)
    )
    var sizes = _farm_taught(runs)
    assert_equal(_next(sizes, "grow.build").memory, 5 * 256 * MIB)
    runs.extend(
        _target_runs(tables, "grow.build", "over", 1, 5 * 256 * MIB, wall, _flat(1, 6 * GIB))
    )
    sizes = _farm_taught(runs)
    var grown = _next(sizes, "grow.build")
    assert_equal(grown.cpu, 1000)
    assert_equal(grown.memory, 30 * 256 * MIB)
    assert_true(grown.from_ == SizedFrom.Class)
    var key = key_of(queued("probe", _step_spec("grow.build")))
    var summary = sizes.summaries.get(key)
    assert_true(Bool(summary))
    assert_equal(summary.value().oom_floor(), 0, "no kill")

    var at = _target_runs(
        tables,
        "full.build",
        "r",
        1,
        GIB + 256 * MIB,
        wall,
        _flat(1, GIB + 256 * MIB),
    )
    assert_equal(_next(_farm_taught(at), "full.build").memory, 7 * 256 * MIB)


def _usual(n: Int) -> List[UInt64]:
    """The peaks of `n` ordinary runs of the farm's `sql` compile: 2.2 to 4.34 GiB."""
    var mib = [UInt64(2250), UInt64(2560), UInt64(3070), UInt64(3480), UInt64(3990), UInt64(4444)]
    var out = List[UInt64]()
    for run in range(n):
        out.append(mib[run % len(mib)] * MIB)
    return out^


# Asserts that a target books the high end of its own recent runs, not one outlier among its
# last 256: the farm's `sql` compile, whose runs peak at 2.2 to 4.34 GiB, booked 15 GiB in the
# window from one run at 12.39 GiB. One such run after 30 others books nothing (5.5 GiB,
# `1.2 x 4,444 MiB + 128 MiB`), nor after the 70 runs of the window; two among the last 32
# book it (15 GiB). Catches the largest peak of the last 256 runs (15 GiB from the outlier
# on).
def test_a_target_books_the_high_end_of_its_recent_runs_not_one_outlier() raises:
    var tables = Tables()
    var wall = _secs(80)
    var heavy = 12_690 * MIB
    var sql = String("sql.build")
    var runs = _target_runs(tables, sql, "a", 30, 16 * GIB, wall, _usual(30))
    runs.extend(_target_runs(tables, sql, "h", 1, 16 * GIB, wall, _flat(1, heavy)))
    var books = _next(_farm_taught(runs), sql)
    assert_equal(books.cpu, 1000)
    assert_equal(books.memory, 11 * GIB // 2)
    assert_true(books.from_ == SizedFrom.Class)
    runs.extend(_target_runs(tables, sql, "b", 70, 16 * GIB, wall, _usual(70)))
    assert_equal(
        _next(_farm_taught(runs), sql).memory, 11 * GIB // 2, "after the window's 70 runs"
    )
    runs.extend(_target_runs(tables, sql, "hh", 2, 16 * GIB, wall, _flat(2, heavy)))
    assert_equal(_next(_farm_taught(runs), sql).memory, 15 * GIB, "two among the last 32")


def _mature(mut tables: Tables, before: Int, books: UInt64) raises:
    """One round of the boundary test: `before` runs of a class, then the over-booking runs."""
    var wall = _secs(60)
    var class_ = String("mature", before, ".build")
    var runs = _target_runs(
        tables, class_, "r", before, 16 * GIB, wall, _flat(before, 1_000_000_000)
    )
    runs.extend(
        _target_runs(tables, class_, "o", 1, 5 * 256 * MIB, wall, _flat(1, 6 * GIB))
    )
    assert_equal(
        _next(_farm_taught(runs), class_).memory,
        books,
        String(before, " runs before"),
    )
    runs.extend(
        _target_runs(tables, class_, "p", 1, 5 * 256 * MIB, wall, _flat(1, 6 * GIB))
    )
    assert_equal(
        _next(_farm_taught(runs), class_).memory, 30 * 256 * MIB, "a second one"
    )


# Asserts the boundary of the high end: a target with 19 runs of its own is not raised by one
# run that used more than its booking (6 GiB under 1.25 GiB, the 20th sample: it still books
# 1.25 GiB), and is raised by a second (7.5 GiB). With 18 runs before it, the one run (the
# 19th sample) raises it at once. Catches a percentile that drops two outliers, or keeps one of 20.
def test_a_mature_target_is_raised_by_a_second_run_above_its_booking_not_the_first() raises:
    var tables = Tables()
    _mature(tables, 18, 30 * 256 * MIB)
    _mature(tables, 19, 5 * 256 * MIB)


def main() raises:
    test_a_class_of_tiny_jobs_books_near_its_peak_from_its_first_run_not_its_kind_or_the_cold_size()
    test_one_large_target_in_a_kind_does_not_raise_the_others()
    test_a_class_never_seen_still_books_the_cold_size()
    test_a_job_that_used_more_than_its_booking_raises_the_next_booking_at_once()
    test_a_target_books_the_high_end_of_its_recent_runs_not_one_outlier()
    test_a_mature_target_is_raised_by_a_second_run_above_its_booking_not_the_first()
    print("test_sizes_follows_use: PASS")
