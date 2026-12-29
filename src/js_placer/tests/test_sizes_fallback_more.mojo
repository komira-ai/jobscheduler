# Ported from crates/js-sched-placer/src/sizes_fallback_tests.rs (the last eight of its sixteen tests).
# The first eight are in test_sizes_fallback.mojo.
#
# The fallback class (`SIZE_FALLBACK_LABEL`): a job whose own class has too few runs is
# booked from the history of the class it names there (a build step's kind, where its
# `size-class` is its target), else from its client's, before the cold size, and every run
# teaches both classes and the client's. The host is the module's: 32 cores and 16 GiB,
# where the module's cold size is two cores and 4 GiB.
#
# Differences from the Rust file: a `Duration` is nanoseconds; the two tests that went
# through a SchedPlacer (`a_pass_books_a_new_target_from_the_runs_its_kind_had_in_earlier_passes`,
# `a_start_teaches_each_kind_from_the_ended_jobs_of_its_targets`) run over `sizes_pass` and
# `learn_ended`; the file's own tracing `Lines` capture is `PlaceLog.capturing()`. Each half
# keeps the helper block below because a test file imports no other test file.

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    Booked,
    EndReason,
    JobEnd,
    JobRecord,
    JobSpec,
    JobState,
    Needs,
    SizedFrom,
)
from js_sizing import Bounds, Day
from js_types import JobId, Labels, SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL, TextMap

from js_placer import (
    ColdSize,
    JobSizes,
    PlaceLog,
    client_key_of,
    fallback_key_of,
    key_of,
    learn_ended,
    log_sized,
    observe,
    sized,
    sized_from,
    set_bounds,
)
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_sizes import (
    GIB,
    MIB,
    MODULE_COLD,
    allocation,
    booked,
    bounds,
    exited,
    needs,
    of_class,
    output,
    queued,
    queued_by,
    ran,
    runs,
    size,
    sizes_pass,
    taught,
)

# The kind every target of these tests is a step of.
comptime KIND = "zig-cc"

# The milliseconds of a day.
comptime DAY_MS: UInt64 = 86_400_000


def _secs(n: UInt64) -> UInt64:
    """A duration of `n` seconds, in nanoseconds."""
    return n * 1_000_000_000


# The spec of a job of the class `class_` whose fallback class is `fallback`, asking `needs`.
def _of_kind(class_: String, fallback: String, var needs_: Needs) raises -> JobSpec:
    var spec = spec_of(needs_^, 600)
    var labels = TextMap()
    _ = labels.insert(String(SIZE_CLASS_LABEL), class_)
    _ = labels.insert(String(SIZE_FALLBACK_LABEL), fallback)
    spec.labels = Labels.from_caller(labels)
    return spec^


# A queued job `id` of the target `class_`, a step of `KIND`, that books nothing.
def _step(id: String, class_: String) raises -> JobRecord:
    return queued(id, _of_kind(class_, String(KIND), needs(0, 0)))


# One run, ten seconds long, of each of `targets` (each its own class, a step of `kind`),
# booked two cores and 4 GiB, peaking at `peak` bytes and using `cpu_ns` of CPU time.
def _kind_runs(
    mut tables: Tables, targets: List[String], kind: String, peak: UInt64, cpu_ns: UInt64
) raises -> List[JobRecord]:
    var out = List[JobRecord]()
    for i in range(len(targets)):
        var spec = _of_kind(targets[i], kind, needs(0, 0))
        out.append(
            ran(
                tables,
                targets[i] + "-run",
                Optional[String](),
                spec^,
                booked(2000, 4 * GIB),
                exited(0, peak, cpu_ns),
            )
        )
    return out^


# Five targets, one run each, that teach `KIND` a peak of `peak` bytes and `cpu_ns` of CPU
# time in ten seconds.
def _five_targets(
    mut tables: Tables, peak: UInt64, cpu_ns: UInt64
) raises -> List[JobRecord]:
    var targets = List[String]("t0", "t1", "t2", "t3", "t4")
    return _kind_runs(tables, targets, String(KIND), peak, cpu_ns)


# `n` runs of the target `class_`, a step of `KIND`, booked two cores and 4 GiB, each
# peaking at `peak` bytes and using `cpu_ns` of CPU time in ten seconds; ids `<class>-<n>`.
def _target_runs(
    mut tables: Tables, class_: String, n: Int, peak: UInt64, cpu_ns: UInt64
) raises -> List[JobRecord]:
    var out = List[JobRecord]()
    for at_ in range(n):
        var id = String(class_, "-", at_)
        var spec = _of_kind(class_, String(KIND), needs(0, 0))
        out.append(
            ran(
                tables,
                id,
                Optional[String](),
                spec^,
                booked(2000, 4 * GIB),
                exited(0, peak, cpu_ns),
            )
        )
    return out^


def _head(jobs: List[JobRecord], n: Int) -> List[JobRecord]:
    """The first `n` of `jobs`."""
    var out = List[JobRecord]()
    for i in range(n):
        out.append(jobs[i].copy())
    return out^


def _books(sizes: JobSizes, job: JobRecord, cpu: UInt64, memory: UInt64, why: String = "") raises:
    """Asserts that `sizes` books `cpu` millicores and `memory` bytes for `job`."""
    var got = size(sizes, job)
    assert_equal(got[0], cpu, why + " (cpu)")
    assert_equal(got[1], memory, why + " (memory)")


def _from(found: Optional[SizedFrom], want: SizedFrom) -> Bool:
    """Whether `found` is `Some(want)`."""
    return Bool(found) and found.value() == want

# Asserts what `sized_from` answers for a job the history does not size: nothing
# for a job that names both its CPU and its memory, one that books the whole host, and any job
# before a host is known; and the name each path is logged with. Catches a log line for a
# job whose size it did not decide.
def test_only_a_job_the_history_sizes_has_a_source() raises:
    var sizes = JobSizes.with_cold(MODULE_COLD)
    var fresh = _step("fresh", "fresh")
    assert_false(Bool(sized_from(sizes, fresh, Day(0))), "no host known")
    set_bounds(sizes, Optional[Bounds](bounds()))
    assert_true(_from(sized_from(sizes, fresh, Day(0)), SizedFrom.Cold))
    var named = queued("named", _of_kind("fresh", String(KIND), needs(500, GIB)))
    assert_false(Bool(sized_from(sizes, named, Day(0))))
    var half = queued("half", _of_kind("fresh", String(KIND), needs(500, 0)))
    assert_true(_from(sized_from(sizes, half, Day(0)), SizedFrom.Cold))
    var whole = queued("whole", _of_kind("fresh", String(KIND), Needs.whole_host()))
    assert_false(Bool(sized_from(sizes, whole, Day(0))))
    assert_equal(SizedFrom.Class.as_str(), "class")
    assert_equal(SizedFrom.Fallback.as_str(), "fallback")
    assert_equal(SizedFrom.Cold.as_str(), "cold")
    assert_equal(SizedFrom.OverCap.as_str(), "over-cap")

# Starts the placed job `id` and ends it after ten seconds with a `peak` and `cpu_ns` of CPU
# time, freeing it.
def _finish(mut tables: Tables, id: String, peak: UInt64, cpu_ns: UInt64) raises:
    var jid = JobId.parse(id)
    _ = tables.jobs.transition(jid, JobState.Placed, JobState.Starting)
    _ = tables.jobs.transition(jid, JobState.Starting, JobState.Running)
    tables.set_ms(tables.clock.now_ns() // 1_000_000 + 10_000)
    _ = tables.jobs.end_and_free(jid, exited(0, peak, cpu_ns), EndReason.Exited)


def _line(job: String, from_: String) -> String:
    """The line the placement of `job` logs, sized from `from_`."""
    return String(
        " INFO a job the history sized was placed job=",
        job,
        " host=a class=",
        job,
        ' sized_from="',
        from_,
        '"',
    )


def _says_sized(lines: List[String]) -> List[String]:
    """The lines that say a job the history sized was placed."""
    var out = List[String]()
    for i in range(len(lines)):
        if "a job the history sized was placed" in lines[i]:
            out.append(lines[i])
    return out^


# Asserts the pass end to end: five targets of a kind run once each through the passes
# (the first placed cold, the next four at the kind's one core and 1.5 GiB, from even the
# one run the kind has; each freed run taught to its kind), and the pass
# then places a new
# target of the kind booked one core and 1.5 GiB from the kind's runs, beside a job that
# names its size and is placed as it names it. Each placement of a job the history sized
# logs one line naming the job, its host, its class and what sized it (`cold` for the
# first, `fallback` after), and the job that names its size logs none. Catches a pass
# that teaches only the target class, so every new target of a build stays cold, and a
# placement log that is lost, names the wrong source or logs a job the history did not size.
#
# Over `sizes_pass`, which does not log: the test says each placement with `log_sized`, in
# the order the pass placed them, from the job as it was queued.
def test_a_pass_books_a_new_target_from_the_runs_its_kind_had_in_earlier_passes() raises:
    var log = PlaceLog.capturing()
    var tables = Tables()
    var sizes = JobSizes.with_cold(MODULE_COLD).with_log(log.copy())
    set_bounds(sizes, Optional[Bounds](bounds()))
    var targets = List[String]("t0", "t1", "t2", "t3", "t4")
    for run in range(len(targets)):
        var target = targets[run]
        _ = tables.submit_with(target, _of_kind(target, String(KIND), needs(0, 0)))
        var placed = sizes_pass(tables, sizes, at(0))
        assert_equal(len(placed), 1)
        var queued_job = queued(target, _of_kind(target, String(KIND), needs(0, 0)))
        log_sized(sizes, queued_job, host("a"), at(0))
        var expected = booked(1000, 6 * 256 * MIB)
        if run == 0:
            expected = booked(2000, 4 * GIB)
        assert_true(allocation(tables, target) == expected, String("run ", run))
        _finish(tables, target, GIB, _secs(10))
    _ = tables.submit_with("fresh", _of_kind("fresh", String(KIND), needs(0, 0)))
    _ = tables.submit_with("named", _of_kind("named", String(KIND), needs(500, GIB)))
    assert_equal(len(sizes_pass(tables, sizes, at(0))), 2)
    log_sized(sizes, queued("fresh", _of_kind("fresh", String(KIND), needs(0, 0))), host("a"), at(0))
    log_sized(sizes, queued("named", _of_kind("named", String(KIND), needs(500, GIB))), host("a"), at(0))
    assert_true(allocation(tables, "fresh") == booked(1000, 6 * 256 * MIB))
    assert_true(allocation(tables, "named") == booked(500, GIB))
    var logged = _says_sized(log.taken())
    var expected_lines = List[String](
        _line("t0", "cold"),
        _line("t1", "fallback"),
        _line("t2", "fallback"),
        _line("t3", "fallback"),
        _line("t4", "fallback"),
        _line("fresh", "fallback"),
    )
    assert_equal(len(logged), len(expected_lines))
    for i in range(len(expected_lines)):
        assert_equal(logged[i], expected_lines[i])

# Asserts that a fallback class with an estimate but no CPU sample (its only run a memory
# kill) gives its memory and the server's cold CPU (half a core here), not the estimator's
# unlearned two cores. Its memory is its one sample, the kill's 2 GiB booking, with the margin
# (2.75 GiB): the kill's 4 GiB floor stays with the target that was killed. Catches a fallback
# that books more CPU than the job would have booked cold.
def test_a_fallback_with_no_cpu_sample_gives_the_cold_cpu() raises:
    var tables = Tables()
    var killed = JobEnd.memory(Optional[Int32](), output(2 * GIB, _secs(5)))
    var oom = ran(
        tables,
        "k0-run",
        Optional[String](),
        _of_kind("k0", String(KIND), needs(0, 0)),
        booked(2000, 2 * GIB),
        killed^,
    )
    var cold = ColdSize(500, MODULE_COLD.memory_bytes)
    var sizes = JobSizes.with_cold(cold)
    set_bounds(sizes, Optional[Bounds](bounds()))
    assert_true(observe(sizes, oom, booked(2000, 2 * GIB)))
    var fresh = _step("fresh", "fresh")
    var got = size(sizes, fresh)
    assert_equal(got[0], 500, "the cold CPU")
    assert_equal(got[1], 11 * 256 * MIB, "the kind's run, not its floor")
    assert_true(_from(sized_from(sizes, fresh, Day(0)), SizedFrom.Fallback))

# Asserts that a fallback class idle over 60 days is no fallback: its five runs on day 0
# size a new target on day 60 and leave it cold on day 61. Catches a stale kind trusted.
def test_a_stale_fallback_class_is_no_fallback() raises:
    var tables = Tables()
    var jobs = _five_targets(tables, GIB, _secs(10))
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var fresh = _step("fresh", "fresh")
    assert_true(_from(sized_from(sizes, fresh, Day(60)), SizedFrom.Fallback))
    assert_true(_from(sized_from(sizes, fresh, Day(61)), SizedFrom.Cold))

# Asserts that a class whose runs are stale keeps its kill floor when its kind sizes it: a
# target killed at 4 GiB on day 0 (floor 8 GiB) whose kind, fresh on day 61, books 1.5 GiB
# books 8 GiB on day 61. Catches a floor dropped on the fallback path.
def test_a_stale_class_keeps_its_kill_floor_under_its_kind() raises:
    var tables = Tables()
    var killed = JobEnd.memory(Optional[Int32](), output(4 * GIB, _secs(5)))
    var oom = ran(
        tables,
        "old-run",
        Optional[String](),
        of_class("old", needs(0, 0)),
        booked(2000, 4 * GIB),
        killed^,
    )
    tables.set_ms(61 * DAY_MS)
    var jobs = List[JobRecord]()
    jobs.append(oom^)
    jobs.extend(_five_targets(tables, GIB, _secs(10)))
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var next = _step("old-next", "old")
    var resources = sized(sizes, next, Day(61)).spec.needs.resources()
    assert_equal(resources.cpu_millis(), 1000)
    assert_equal(resources.memory_bytes(), 8 * GIB)
    assert_true(_from(sized_from(sizes, next, Day(61)), SizedFrom.Fallback))

# Asserts that a server's start teaches the kind from the ended jobs the store holds
# (`learn_ended`, taught before any host is known): after five ended targets
# of a kind, the first pass places a new target of the kind at the kind's size. Catches a
# restart that forgets every kind until its targets run again.
def test_a_start_teaches_each_kind_from_the_ended_jobs_of_its_targets() raises:
    var tables = Tables()
    _ = _five_targets(tables, GIB, _secs(10))
    var sizes = JobSizes.with_cold(MODULE_COLD)
    assert_equal(learn_ended(tables.jobs, sizes, at(0)), 5)
    set_bounds(sizes, Optional[Bounds](bounds()))
    _ = tables.submit_with("fresh", _of_kind("fresh", String(KIND), needs(0, 0)))
    assert_equal(len(sizes_pass(tables, sizes, at(0))), 1)
    assert_true(allocation(tables, "fresh") == booked(1000, 6 * 256 * MIB))

# The runs of a kind `check` as a farm measured it: 31 targets whose runs peak at 0.27 GiB
# and one heavy target, `heavy`, whose run peaked at 7 GiB; one run each, one core each.
def _check_kind(mut tables: Tables) raises -> List[JobRecord]:
    var light = List[String]()
    for at_ in range(31):
        light.append(String("check-t", at_))
    var cpu = _secs(10)
    var jobs = _kind_runs(tables, light, "check", GIB * 27 // 100, cpu)
    jobs.extend(_kind_runs(tables, List[String]("heavy"), "check", 7 * GIB, cpu))
    return jobs^


# Asserts the farm's case: a new target of the kind `check`, whose other targets peak at
# 0.27 GiB and one at 7 GiB, books 1 GiB (the kind's median run, 0.27 GiB with the margin, at
# least 1 GiB), not the 8.75 GiB its kind's largest peak asks for; the heavy target itself
# books its own 8.75 GiB. Then its own runs take over from the first: a first run that peaked
# at 3 GiB, over its 1 GiB booking, books its class 3.75 GiB next (its own peak with the
# margin), and a later run at 0.27 GiB does not lower it below its largest recent peak.
# Catches a fallback that books its kind's heaviest target for every new target, and a target
# that needed more than its kind's typical run held at that figure after its first run.
def test_a_new_check_target_books_its_kinds_median_run_not_its_heaviest_and_its_own_runs_take_over() raises:
    var tables = Tables()
    var jobs = _check_kind(tables)
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var fresh = queued("check-new", _of_kind("check-new", "check", needs(0, 0)))
    var memory = size(sizes, fresh)[1]
    assert_true(memory != 35 * 256 * MIB, "not the kind's largest peak, 8.75 GiB")
    assert_equal(memory, GIB, "the kind's median run")
    assert_true(_from(sized_from(sizes, fresh, Day(0)), SizedFrom.Fallback))
    var heavy = queued("heavy-next", _of_kind("heavy", "check", needs(0, 0)))
    assert_equal(size(sizes, heavy)[1], 35 * 256 * MIB, "its own peak")

    var over = exited(0, 3 * GIB, _secs(10))
    jobs.append(
        ran(
            tables,
            "check-new-0",
            Optional[String](),
            _of_kind("check-new", "check", needs(0, 0)),
            booked(1000, GIB),
            over^,
        )
    )
    sizes = taught(jobs, booked(1000, GIB))
    var next = queued("check-new-1", _of_kind("check-new", "check", needs(0, 0)))
    assert_equal(size(sizes, next)[1], 15 * 256 * MIB, "its first run, 3 GiB")
    assert_true(_from(sized_from(sizes, next, Day(0)), SizedFrom.Class))
    var light = exited(0, GIB * 27 // 100, _secs(10))
    jobs.append(
        ran(
            tables,
            "check-new-2",
            Optional[String](),
            _of_kind("check-new", "check", needs(0, 0)),
            booked(1000, GIB),
            light^,
        )
    )
    sizes = taught(jobs, booked(1000, GIB))
    assert_equal(size(sizes, next)[1], 15 * 256 * MIB, "its largest recent peak")

# Asserts that the client's whole history, the last stand-in, books its median run too: a
# job of a new class that names no fallback, of a client whose runs are the `check` kind's
# (31 at 0.27 GiB, one at 7 GiB), books 1 GiB from its client, not 8.75 GiB. Catches the
# client's history booking its heaviest class for every new class.
def test_a_new_class_without_a_fallback_books_its_clients_median_run_not_its_heaviest() raises:
    var tables = Tables()
    var jobs = _check_kind(tables)
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var unlabelled = queued("unlabelled", of_class("unlabelled", needs(0, 0)))
    assert_equal(size(sizes, unlabelled)[1], GIB)
    assert_true(_from(sized_from(sizes, unlabelled, Day(0)), SizedFrom.Fallback))


def main() raises:
    test_only_a_job_the_history_sizes_has_a_source()
    test_a_pass_books_a_new_target_from_the_runs_its_kind_had_in_earlier_passes()
    test_a_fallback_with_no_cpu_sample_gives_the_cold_cpu()
    test_a_stale_fallback_class_is_no_fallback()
    test_a_stale_class_keeps_its_kill_floor_under_its_kind()
    test_a_start_teaches_each_kind_from_the_ended_jobs_of_its_targets()
    test_a_new_check_target_books_its_kinds_median_run_not_its_heaviest_and_its_own_runs_take_over()
    test_a_new_class_without_a_fallback_books_its_clients_median_run_not_its_heaviest()
    print("test_sizes_fallback_more: PASS")
