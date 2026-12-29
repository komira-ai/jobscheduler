# Ported from crates/js-sched-placer/src/sizes_fallback_tests.rs (the first eight of its sixteen tests).
# The other eight are in test_sizes_fallback_more.mojo.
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

# Asserts that a target with no runs of its own is booked what its kind's runs used, where
# it was booked the cold size before: five targets of the kind, one run each with a 1 GiB peak
# and one core, give a new target of the kind one core and 1.5 GiB (`1.2 x 1 GiB + 128 MiB`
# rounded up to 256 MiB), and give each of those five targets (one run of their own) the same.
# The same job without the fallback label, or naming a kind with no runs, is booked from its
# client's history (every run of the client taught it: the same figures, `sized_from`
# fallback) and, for a client with no run, the cold size. Catches a fallback label that is not
# read, a run not taught to its kind, and a client's history that is not the last fallback.
def test_a_target_with_no_runs_is_booked_from_its_kinds_runs_else_its_clients_before_the_cold_size() raises:
    var tables = Tables()
    var jobs = _five_targets(tables, GIB, _secs(10))
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var kind_cpu: UInt64 = 1000
    var kind_memory = 6 * 256 * MIB
    var fresh = _step("fresh", "fresh")
    _books(sizes, fresh, kind_cpu, kind_memory, "from the kind")
    assert_true(_from(sized_from(sizes, fresh, Day(0)), SizedFrom.Fallback))
    _books(sizes, _step("t0-again", "t0"), kind_cpu, kind_memory)
    var unlabelled = queued("unlabelled", of_class("fresh", needs(0, 0)))
    _books(sizes, unlabelled, kind_cpu, kind_memory, "no fallback: the client's")
    assert_true(_from(sized_from(sizes, unlabelled, Day(0)), SizedFrom.Fallback))
    var other = queued("other", _of_kind("fresh", "cargo-test", needs(0, 0)))
    _books(sizes, other, kind_cpu, kind_memory, "another kind: the client's")
    var stranger = queued_by(
        Optional[String]("stranger"), "stranger", _of_kind("fresh", String(KIND), needs(0, 0))
    )
    _books(sizes, stranger, 2000, 4 * GIB, "another client")
    assert_true(_from(sized_from(sizes, stranger, Day(0)), SizedFrom.Cold))

def _after(
    kind_jobs: List[JobRecord], small: List[JobRecord], runs_: Int, next: JobRecord
) raises -> Tuple[UInt64, UInt64, Optional[SizedFrom]]:
    """What the history of the kind's runs and the first `runs_` of the target's books for `next`."""
    var jobs = kind_jobs.copy()
    jobs.extend(_head(small, runs_))
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var got = size(sizes, next)
    return (got[0], got[1], sized_from(sizes, next, Day(0)))


# Asserts how a target's own runs take over from its kind: with a kind whose runs peak at
# 3 GiB and use three cores (3.75 GiB), a target whose runs peak at 512 MiB and use half a
# core books its own size (half a core and 1 GiB, the least) from its first run on, not the
# kind's memory. A target whose runs carry no CPU sample books its own memory and the kind's
# CPU; with no fallback and no CPU sample anywhere (another client's class of five such runs)
# it books the cold CPU, not the estimator's two cores. Catches a target held at its kind's
# largest peak after runs of its own, and a learned CPU replaced by the kind's.
def test_a_targets_own_runs_size_it_from_its_first_run_and_not_its_kinds_largest_peak() raises:
    var tables = Tables()
    var kind_jobs = _five_targets(tables, 3 * GIB, _secs(30))
    var small = _target_runs(tables, "small", 5, MIB * 512, _secs(5))
    var next = _step("small-next", "small")
    var kind = 15 * 256 * MIB
    var none_yet = _after(kind_jobs, small, 0, next)
    assert_equal(none_yet[0], 3000, "no run of its own: the kind's")
    assert_equal(none_yet[1], kind, "no run of its own: the kind's")
    assert_true(_from(none_yet[2], SizedFrom.Fallback), "no run of its own: the kind's")
    for n in range(1, 6):
        var own = _after(kind_jobs, small, n, next)
        var why = String(n, " runs: its own")
        assert_equal(own[0], 500, why)
        assert_equal(own[1], GIB, why)
        assert_true(_from(own[2], SizedFrom.Class), why)

    var jobs = kind_jobs.copy()
    jobs.extend(_target_runs(tables, "silent", 2, MIB * 512, 0))
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    _books(sizes, _step("silent-next", "silent"), 3000, GIB)
    var alone = queued("alone", of_class("silent", needs(0, 0)))
    _books(sizes, alone, 3000, GIB, "no fallback: the client's CPU, its own memory")

    var other_tables = Tables()
    var mute = List[JobRecord]()
    for at_ in range(5):
        mute.append(
            ran(
                other_tables,
                String("mute-", at_),
                Optional[String]("mute"),
                of_class("mute", needs(0, 0)),
                booked(2000, 4 * GIB),
                exited(0, MIB * 512, 0),
            )
        )
    var mute_sizes = taught(mute, booked(2000, 4 * GIB))
    var mute_next = queued_by(
        Optional[String]("mute"), "mute-next", of_class("mute", needs(0, 0))
    )
    _books(mute_sizes, mute_next, 2000, GIB, "settled, no CPU sample: the cold CPU")

def _killed(at_booking: UInt64) -> JobEnd:
    """A run its host's memory ended at `at_booking` bytes."""
    return JobEnd.memory(Optional[Int32](), output(at_booking, _secs(5)))


# Asserts that a memory kill raises the target that was killed and teaches its kind the kill,
# and that the kind books that floor for a new target only while its kills are frequent:
# with a kind at 1.5 GiB, a target killed at 1.5 GiB books 3 GiB next (its floor, twice the
# booking it died at), while a new target of the kind books the kind's median run, 1.5 GiB.
# Killed again at its 3 GiB, the target books 6 GiB; that second kill event of the kind within
# 256 runs makes its kills frequent, and a new target books the kind's floor, 6 GiB.
# Catches a kill floor lost because the size came from the kind, a kind's one kill that
# books every new target at its floor (3 GiB), and a kind whose kills keep coming that does
# not.
def test_a_kill_raises_its_target_and_the_kinds_floor_books_new_targets_only_while_kills_recur() raises:
    var tables = Tables()
    var jobs = _five_targets(tables, GIB, _secs(10))
    var first = 6 * 256 * MIB
    var oom = ran(
        tables,
        "oom-run",
        Optional[String](),
        _of_kind("oom", String(KIND), needs(0, 0)),
        booked(1000, first),
        _killed(first),
    )
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    assert_true(observe(sizes, oom, booked(1000, first)))
    jobs.append(oom^)
    var raised = 2 * first
    _books(sizes, _step("oom-next", "oom"), 1000, raised)
    _books(sizes, _step("sibling", "sibling"), 1000, first, "one kill: the kind's median run")
    var again = ran(
        tables,
        "oom-again",
        Optional[String](),
        _of_kind("oom", String(KIND), needs(0, 0)),
        booked(1000, raised),
        _killed(raised),
    )
    assert_true(observe(sizes, again, booked(1000, raised)))
    _books(sizes, _step("oom-next", "oom"), 1000, 2 * raised)
    _books(
        sizes,
        _step("sibling", "sibling"),
        1000,
        2 * raised,
        "two kill events in 256 runs: the kind's floor",
    )

# Asserts the farm's measured stand-in (`busybox_pin`): a kind one of whose targets was killed
# at the 4 GiB cold booking holds an 8 GiB floor, and the 32 runs of its other targets since
# peak at 215 MiB; a new target of the kind books 1 GiB (the kind's median run with the margin,
# `fallback`), not the kind's 8 GiB, while the killed target books its own 8 GiB floor
# (`class`). Catches a new target booked its kind's floor (8 GiB, on 607 runs in the window).
def test_a_new_target_books_its_kinds_median_not_the_floor_of_another_targets_kill() raises:
    var tables = Tables()
    var killed = JobEnd.memory(Optional[Int32](), output(4 * GIB, _secs(5)))
    var oom = ran(
        tables,
        "pin-oom-run",
        Optional[String](),
        _of_kind("pin-oom", String(KIND), needs(0, 0)),
        booked(1000, 4 * GIB),
        killed^,
    )
    var targets = List[String]()
    for n in range(32):
        targets.append(String("pin", n))
    var jobs = List[JobRecord]()
    jobs.append(oom^)
    jobs.extend(_kind_runs(tables, targets, String(KIND), 215 * MIB, _secs(1)))
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var fresh = _step("pin-new", "pin-new")
    assert_equal(size(sizes, fresh)[1], GIB)
    assert_true(_from(sized_from(sizes, fresh, Day(0)), SizedFrom.Fallback))
    var own = _step("pin-oom-next", "pin-oom")
    assert_equal(size(sizes, own)[1], 8 * GIB)
    assert_true(_from(sized_from(sizes, own, Day(0)), SizedFrom.Class))

# Asserts that a kind teaches a new target from even one run, and that one whose runs reach
# the host's memory does not: one run, or two, of the kind give a new target the kind's CPU
# (a core) and memory (1.5 GiB); a kind whose runs reach the host's memory gives its CPU and
# leaves the memory at the cold size, not the whole host. Catches a kind of one run ignored,
# and a whole-host booking handed from a kind to a target that may be small.
def test_a_kind_of_one_run_sizes_a_new_target_and_one_over_the_host_leaves_its_memory_cold() raises:
    var tables = Tables()
    var cpu = _secs(10)
    var jobs = _kind_runs(tables, List[String]("a0", "a1"), String(KIND), GIB, cpu)
    var fresh = _step("fresh", "fresh")
    var sizes = taught(_head(jobs, 1), booked(2000, 4 * GIB))
    var kind_memory = 6 * 256 * MIB
    _books(sizes, fresh, 1000, kind_memory, "one run")
    assert_true(_from(sized_from(sizes, fresh, Day(0)), SizedFrom.Fallback))
    sizes = taught(jobs, booked(2000, 4 * GIB))
    _books(sizes, fresh, 1000, kind_memory, "two runs")
    assert_true(_from(sized_from(sizes, fresh, Day(0)), SizedFrom.Fallback))
    var huge = _kind_runs(tables, List[String]("h0", "h1"), "huge-kind", 14 * GIB, cpu)
    var huge_sizes = taught(huge, booked(2000, 16 * GIB))
    var fresh_huge = queued("fresh-huge", _of_kind("fresh", "huge-kind", needs(0, 0)))
    _books(huge_sizes, fresh_huge, 1000, 4 * GIB, "a kind over the host: its CPU, the cold memory")
    assert_true(_from(sized_from(huge_sizes, fresh_huge, Day(0)), SizedFrom.Cold))

# Asserts that a target whose own runs reach the host's memory books the whole of it with a
# kind behind it too, at the kind's CPU in place of the cold CPU. Catches a kind's small size
# handed to a target whose own runs say it needs the whole host.
def test_a_target_whose_runs_reach_the_host_books_all_of_it_with_a_kind_behind_it() raises:
    var tables = Tables()
    var jobs = _five_targets(tables, GIB, _secs(10))
    var end = exited(0, 14 * GIB, _secs(10))
    jobs.extend(runs(tables, "huge", 2, "huge", booked(2000, 16 * GIB), end))
    var sizes = taught(jobs, booked(2000, 16 * GIB))
    var next = _step("huge-next", "huge")
    _books(sizes, next, 1000, 16 * GIB)
    assert_true(_from(sized_from(sizes, next, Day(0)), SizedFrom.OverCap))

@fieldwise_init
struct _OnDay(Copyable, Movable):
    """What a history books for a job on a day, and from which history."""

    var cpu: UInt64
    var memory: UInt64
    var from_: Optional[SizedFrom]


def _sized_on(sizes: JobSizes, next: JobRecord, day: UInt32) raises -> _OnDay:
    """What `sizes` books for `next` on `day`, and from which history."""
    var resources = sized(sizes, next, Day(day)).spec.needs.resources()
    return _OnDay(resources.cpu_millis(), resources.memory_bytes(), sized_from(sizes, next, Day(day)))


# Asserts that a target whose five runs are over 60 days old (stale: no estimate) is booked
# from its kind's fresh runs, and from its own on the last day they are fresh. Catches a
# stale class counted as settled, which books the cold size though its kind knows better.
def test_a_target_whose_own_runs_are_stale_is_booked_from_its_kind() raises:
    var tables = Tables()
    var end = exited(0, 2 * GIB, _secs(30))
    var jobs = runs(tables, "old", 5, "old", booked(2000, 4 * GIB), end)
    tables.set_ms(61 * DAY_MS)
    jobs.extend(_five_targets(tables, GIB, _secs(10)))
    var sizes = taught(jobs, booked(2000, 4 * GIB))
    var next = _step("old-next", "old")
    var own = _sized_on(sizes, next, 60)
    assert_equal(own.cpu, 3000, "fresh on day 60")
    assert_equal(own.memory, 11 * 256 * MIB, "fresh on day 60")
    assert_true(_from(own.from_, SizedFrom.Class), "fresh on day 60")
    var kind = _sized_on(sizes, next, 61)
    assert_equal(kind.cpu, 1000, "stale on day 61")
    assert_equal(kind.memory, 6 * 256 * MIB, "stale on day 61")
    assert_true(_from(kind.from_, SizedFrom.Fallback), "stale on day 61")

# Asserts that a job whose fallback label names its own class teaches that class once (one
# sample, not two; and its client's history once), and has no fallback class; and that a fallback class is keyed as the
# `size-class` of that name is, under the job's own client and platform: the runs of a
# target named `zig-cc` are the history of the kind `zig-cc`, and another client's or
# platform's `zig-cc` is another class. Catches a run counted twice (five runs would settle
# a class on three), and a kind shared across tenants or platforms.
def test_a_fallback_class_is_the_class_of_that_name_for_the_jobs_client_and_platform() raises:
    var tables = Tables()
    var same = ran(
        tables,
        "same",
        Optional[String](),
        _of_kind("k", "k", needs(0, 0)),
        booked(2000, 4 * GIB),
        exited(0, GIB, _secs(10)),
    )
    assert_false(Bool(fallback_key_of(same)))
    var only = List[JobRecord]()
    only.append(same^)
    var sizes = taught(only, booked(2000, 4 * GIB))
    assert_equal(len(sizes.summaries), 2, "the class and the client's history")
    var job = queued("k", of_class("k", needs(0, 0)))
    var key = key_of(job)
    var own = sizes.summaries.get(key)
    assert_true(Bool(own) and own.value().samples() == 1)
    var client = client_key_of(job)
    var whole = sizes.summaries.get(client)
    assert_true(Bool(whole) and whole.value().samples() == 1)

    var fresh = _step("fresh", "fresh")
    var named = queued("named", of_class(String(KIND), needs(0, 0)))
    assert_true(fallback_key_of(fresh) == Optional(key_of(named)))
    assert_false(Bool(fallback_key_of(named)), "no label: no fallback")
    var arm = _of_kind("fresh", String(KIND), needs(0, 0))
    arm.constraints.arch = Optional[String]("aarch64")
    var arm_key = fallback_key_of(queued("arm", arm^))
    assert_true(arm_key != fallback_key_of(fresh), "a platform's own")
    var alice = queued_by(
        Optional[String]("alice"), "alice", _of_kind("fresh", String(KIND), needs(0, 0))
    )
    assert_true(fallback_key_of(alice) != fallback_key_of(fresh), "a client's own")


def main() raises:
    test_a_target_with_no_runs_is_booked_from_its_kinds_runs_else_its_clients_before_the_cold_size()
    test_a_targets_own_runs_size_it_from_its_first_run_and_not_its_kinds_largest_peak()
    test_a_kill_raises_its_target_and_the_kinds_floor_books_new_targets_only_while_kills_recur()
    test_a_new_target_books_its_kinds_median_not_the_floor_of_another_targets_kill()
    test_a_kind_of_one_run_sizes_a_new_target_and_one_over_the_host_leaves_its_memory_cold()
    test_a_target_whose_runs_reach_the_host_books_all_of_it_with_a_kind_behind_it()
    test_a_target_whose_own_runs_are_stale_is_booked_from_its_kind()
    test_a_fallback_class_is_the_class_of_that_name_for_the_jobs_client_and_platform()
    print("test_sizes_fallback: PASS")
